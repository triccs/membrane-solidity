# Campaign Trials + the probe-gated curriculum (NN starters, MEASURED)

2026-09-29 → 2026-09-30. Owner priority: NEURAL-NET brains (kind 2+) on the
real product path, all three Genesis starter lines; tabular only as reference.

    founder (script/data/genesis-stars.json, kind 2)
      -> starter pet          (Genesis.mintStarter's op: a bud of the founder)
      -> WorldCampaign.budFromPet(W1)      -> train / PROBE / Trial
      -> WorldCampaign.budFromBud(W2..W4)  -> train / PROBE / Trial

Owner rulings 2026-09-30 answered here: (1) enforce the probe-gated
curriculum ON CHAIN; (2) make W1 harder with ONE skill, a Trial of unseen
draws; (3) finish W2; (4) promote NN buds into W3/W4; (5) UI guide.

## 0. Results at a glance

> **2026-10-03 (W5 / W6 flow lane, §23-§24):** W5 Delivery and W6 Farm are
> rebuilt on the W1 flow convention (FlowTracks lessons, pooled EVENT_COUNT
> Trials) with W1 lineage retention armed. Held-out (seeds 700-739): W5
> certifies 97.5 / 100 / 95% per line; W6 55 / 65 / 15% (K1 fails); W1 is kept
> in 60-84% (W5) / 33-87% (W6) of KEEP calls (K2 fails; was 18% / 2%). Merged
> with the verb-learning lane 2026-10-04 (§24.6): W5 / W6 carry no brain spec,
> so the learner change does not touch them.
>
> **2026-10-04 (W5 pick-rule correction, §25):** the §23.2 pick rule selects
> W5 rungs DSLOW, DLANE, DTRIAL, which now ship (the numbers above are the
> superseded DSLOW, DLANE config). Held-out: W5 certifies 72.5 / 67.5 / 79.5%
> (K1 fails), KEEP 74 / 93 / 71% (K2 fails), K3 fails on two driller arms;
> the largest W5 probe costs 29.27M gas. Switching back is owner flag 10.
>
> **2026-10-04 (per-call gas, §26):** an assembly forward kernel and a
> word-at-a-time race prologue cut every kind-3 call 40-50% and kind-2 calls
> 12-20% with logs unchanged (W4 Trial 29.3M -> 19.1M). The shipped 3-rung W5
> still had probes up to 24.6M, so W5 probes now review 5 graduated-rung draws,
> not 8 (§26.9): W5 probe <= 21.0M, certification and control arms unchanged
> or better on held-out. Every chain-measured player call is under 24M.
>
> **2026-10-03 (verb-learning lane, §22):** the masked JUMP step now trains
> toward max(TD target, realised return) — its bootstrap read the frozen
> heads at an aliased landing cell. W3 certifies 87 / 100 / 95% on a fresh
> population (was 74 / 74 / 49% on the same seeds) and 95 / 98 / 87% on
> seeds 300-339 (was 68 / 75 / 59%); W1/W2 byte-exact; on chain 501/501
> lines = twin. W4 and W5 are unchanged (their residual failures are a
> gate/protocol gap and a lesson-coverage hole, §22.12).
>
> **2026-10-02 update (owner rulings #1-#4, §9-§14):** the multipliers were
> swept (no setting meets the pre-registered objective; 1.5x / 1.3x / 7-of-8
> stay as the measured frontier optimum, §10); the Trial is LOCKED until every
> rung graduated; the rung-necessity ablation cut J1 — **W1 is now TURNS, J3,
> GOO** (99 / 100 / 97% certify, §11); lineage retention is on chain and armed
> (§13) — W1 -> W2 keeps W1 in 0-3% of buds at every rehearsal rate, so W2 is
> uncertifiable until its content shares W1's flow convention; M5 retired on
> gated worlds; the stop rule, resumeTraining and EVENT_COUNT gate (§12). The
> table below is the 2026-09-30 state.

Pre-registered criterion (§4.1): after the full curriculum a bud passes a
FRESH-draw probe of EVERY rung (8 draws never registered anywhere, greedy,
each <= ceil(1.5 x optimal)) AND certifies the Trial within 5 attempts;
target >= 90% of seeds per starter line. Numbers are on the EXACT on-chain
protocol (the documented player: train 16, probe, repeat; rebirth after 800
races on one rung), 180 seeds per line, via the byte-exact engine twin (§5)
whose W1/W2 output equals the deployed contracts' log for log.

| world | ladder | ring | balanced | memorizers (single rung, 40 Trial attempts) |
|---|---|---|---|---|
| W1 Movement (flow) | **93%** (168/180) | **94%** (170/180) | **93%** (167/180) | 13/480 = 2.7% (frozen/BLIND 0/120) |
| W2 Venturi (from the W1-certified) | **99%** (176/178) | **98%** (173/176) | **98%** (173/177) | ~15% (17/115) — one-lesson family, §2.3 |
| W4 Shooting (promoted kind 3, from the W1-certified) | 1/2 | 2/2 | 2/2 | on chain, §6.1 |
| W3 Jumping (promoted kind 3, JUMP head only) | 0 | 0 | 0 | does not certify — §6.2 (needs an engine / content change) |

Gas (measured on chain, CampaignPathSim): a probe <= 14 races, **max 20.7M**
(mean 3.3M per race); pooled W1 Trial ~18-20M after shortening the Trial
family to 3-4 junctions (the 5-7-junction draft measured 29.5M — over the
24M budget); W2 Trial 10.5-10.9M. WorldCampaign runtime size: see §7.

## 1. Why the old W1 could not work for an NN (MEASURED)

1. **The old W1 rungs contradict each other for a local observer.** An NN
   (and a tabular row) sees only the four cells one speed-step away plus tile
   speeds — no coordinates. The ORACLE local policy (per observation, the
   action with the least summed regret over every optimal-path cell of every
   track, scratch alias.py) over ROOKIE + the ladders **DNFs ROOKIE** (100 vs
   11 ticks): ROOKIE's up-going corridors are the ladder lanes' down-going
   corridors with the opposite optimal action; the venturi ring likewise.
   "An NN bud masters only the rung it trained last" (the 2026-09-29
   finding) was partly this: the curriculum asked one brain for two
   contradictory policies.
2. **The ladders alone ARE jointly learnable** (oracle within 1.13x), and a
   3J-only memorizer certified the old Trial 3/5 because 3J already holds
   every ladder observation: for a local policy, memorizing a complete
   lesson IS generalizing.
3. **Design rule that falls out**: a world's tracks must share ONE flow
   convention (a consistent observation -> action map), and a Trial that
   single-rung memorizers fail must COMPOSE lessons no single rung holds.

## 2. W2: the luck hole and why the venturi family is one lesson

### 2.1 The luck hole (2026-09-29)
`_buildVenturi(salt)` draws only goo-top/bottom x start row 5/6/7; salts
0x0A/0x0B/0x0C collide, so the registered Trial (0x0C) was byte-identical to
rungs 0x0A and 0x0B — the guard compared ids. FIXED on chain: the TILE GUARD
(§4.4) refuses any trial / probe / Trial-pool track whose tiles equal a rung's
(test_tile_guard_refuses_a_redrawn_rung re-registers the old W2 and reverts).

### 2.2 The 1536-layout sweep (scratch w2mass, 2026-09-29)
All 512 east-goo masks x 3 start rows against curriculum-certified and
single-rung memorizer populations (NN and tabular): **no layout separates
them** (tabular memorizers 6-13/24 on every layout).

### 2.3 Why (proof)
The driving line is the OUTER ring lane; the east goo sits on the inner lane
beside it and never touches the line. The time-optimal finish depends only on
the start row (19/20/19 ticks for rows 5/6/7, every mask). A reactive local
policy cannot choose a rotation from the start cell (both arcs look the same
there), so the only learnable venturi policy is "always clockwise", within
1.11x of optimal on every layout. The family is ONE lesson: a brain that
drives one venturi drives all of them. Memorizer separation inside this
family is impossible by construction.

### 2.4 What shipped for W2
Rungs = the three DISTINCT layouts (0x0A, 0x0E, 0x2D; 0x0B dropped), one
shared 8-layout probe pool, a 16-layout pooled Trial excluding every rung AND
probe layout, per race <= 1.3x optimal, 7 of 8. Certification 98-99% of
W1-certified buds; single-rung memorizers ~15% (they are venturi drivers —
the 2400-race memorizer over-trains and 85% LOSE the ring, which is the
probe gate's "stop before overfitting" made visible). OWNER FLAG: making W2 a
multi-lesson world needs new content (§8).

## 3. W1 redesigned: the FLOW family (one skill: junction reading)

script/FlowTracks.sol (Python twin flow.py, hash-pinned by
test/FlowTracks.t.sol): every track flows down and east. Blocks: lead-in
corridors (goo behind the start), junction blocks (stride 5/7/9, fast lane
west or east; texture 0 = speed-2 vs road, 1 = road vs goo), 1-cell spacers,
jogs (drop, corner, k cells east). Oracle local policy over every family:
**0 conflicts, within 1.00-1.04x of optimal on every draw** (with the
classic unspaced ladder blocks: 1.13-1.33x).

| rung | family | lesson track | teaches |
|---|---|---|---|
| R1 J1 | one speed junction | draw 27 | read tile speed at a fork |
| R2 TURNS | lead-ins + corners, no junctions | draw 16 | follow the flow (right/down), corners |
| R3 J3 | three speed junctions | draw 25 | junction sequences |
| R4 GOO | 2-3 road-vs-goo junctions | draw 9 | avoid sticky lanes |
| Trial | lead-in, 3-4 mixed junctions, 1-2 jogs | 16-draw pool | ALL of it, nothing else |

Coverage check: every observation on a Trial draw's optimal line occurs on
some rung-family draw (scratch cov.py; an earlier draft whose jogs ran
straight into junction blocks left 3 observations untaught and cost ~20% of
Trials — fixed with a spacer after every jog). Lesson tracks were chosen by a
held-out search (300 random rung-draw combinations on seeds 0-11, top 12
validated on seeds 100-139, the pick reported on seeds 300-359 and the
path-exact 0-179): out-of-sample spread between combinations was 70-97%, so
the lesson choice matters.

Separation (W1, Trial = 7 of 8 draws within 1.3x, 40 attempts per brain):

| arm | certify |
|---|---|
| curriculum buds (3 lines x 40) | 118-120 / 120 within 5 attempts |
| single-rung memorizers (4 rungs x 4 lines incl. blank x 30, 2400 races each) | 13 / 480 |
| frozen starters + BLIND | 0 / 120 |

The 13 memorizer passes are brains that ALSO pass every rung's probe (e.g. 5
of 30 blank NNs trained on TURNS alone pick fast lanes too): lucky
generalists, not track memory. No bar from 1.15x to 1.5x removes them
(they are near-optimal), and the old "3J-only certifies 3/5" hole is closed
(3J memorizers 0/120).

## 4. The probe-gated curriculum (ON CHAIN, WorldCampaign)

### 4.1 Mechanism
- `setCurriculum(world, pools[][], prereqs[], Gate)` (owner, set-once): per
  rung a PROBE POOL of family draws, each tile-checked against every rung
  and packed with its on-chain time-optimal finish (CurriculumLib); per rung
  a prerequisite mask (earlier rungs only; empty = linear).
- `probe(world, slot, rung)`: eval-only. `probeRaces` greedy races on the
  rung's pool (consecutive draws from a per-attempt keccak offset), then
  `reviewRaces` over the OTHER graduated rungs' pools (round-robin), every
  race <= ceil(opt x probeMultBps / 1e4); stops at the first miss. Passing an
  unlocked, ungraduated rung of an uncertified bud GRADUATES it. Emits
  Probe(... steps[], bars[]).
- `train()`: refuses a graduated rung (RungGraduated) and a rung whose
  prerequisites have not graduated (RungLocked); after the first graduation
  every `rehearseEvery`-th lifetime race REHEARSES a graduated rung
  (round-robin) and NN alpha drops to `alphaAfterPpm`.
- `setTrialPool(world, tracks, multBps, need)`: the pooled Trial (race r on
  draw (seedBase + r) % K, per race within ceil(opt x mult), >= need of 8).
- Certified buds never train; Trials and probes are free beyond gas; the
  Trial is NOT gated on graduation (a prodigy may certify early).
- Legacy worlds (no curriculum set) are byte-exact: any rung, any count, the
  single-track mean Trial.

### 4.2 Measured gate constants
Ablations on the shipped content (probe 6 + review 8, rehearse 1 in 4, alpha
3,125 after the first graduation), one lever off at a time, 60 held-out seeds
per line (seeds 300-359), pass = the §0 criterion:

| arm | ladder | ring | balanced | median training races (l/r/b) |
|---|---|---|---|---|
| **shipped** | **97%** | **95%** | **97%** | 1,464 / 352 / 944 |
| no review (probe = current rung only) | 30% | 62% | 25% | 736 / 240 / 536 |
| no rehearsal | 57% | 85% | 38% | 6,320 / 2,200 / 7,720 |
| no alpha drop (6,250 throughout) | 92% | 93% | 93% | 2,216 / 1,136 / 1,432 |
| rehearse 1 in 3 | 90% | 98% | 90% | 1,232 / 304 / 712 |
| rehearse 1 in 6 | 88% | 93% | 92% | 2,152 / 472 / 1,488 |
| none of the three (the 2026-09-29 contract) | 25% | 35% | 7% | 704 / 272 / 704 |
| alpha 1,562 after (PN8/RT6) | 82% | 90% | 95% | |
| head-only mask 0x0F after 1st graduation | 0-5% | | | (features frozen: later rungs unlearnable) |
| probe 8 + review 6 (path-exact, 180 seeds) | 90% | 93% | 91% | |
| **probe 6 + review 8 (path-exact, 180 seeds)** | **93%** | **94%** | **93%** | 1,568 / 384 / 848 |

Probe multiple 1.5x (graduation = competence; 1.3x graduation made the
ladder line need 3-5x the races); Trial 1.3x, 7 of 8 (near-best driving).
Pool size 8 (12/16 no better). Race cost on the shipped gate: median 1,568 /
384 / 848 training races (p90 4,672 / 1,200 / 2,064), median probes 98 / 24
/ 53, rebirths as needed (max lives 8 / 5 / 7).

### 4.3 Anti-forgetting: what does the work
The CUMULATIVE PROBE (review) is what stops a bud graduating while it has
forgotten; REHEARSAL is what makes that state reachable (without it the
review keeps failing and races triple); the HALVED ALPHA damps churn. What
still slips: 6-7% of buds lose one J1 layout or one J3 junction pattern that
the 8 review races did not sample (fresh-probe failures after certification
— every one of those buds still certifies the Trial).

### 4.4 The tile guard
Every trained track vs every evaluated track is compared by keccak256(w, h,
tiles) at registration (CurriculumLib.requireUnseen / packPool): the legacy
single trialTrack (`_register`), every probe-pool draw and every Trial-pool
draw. Unit tests that re-added ROOKIE as their own trial now use
TrackData.ROOKIE_PAVED (goo cell paved).

## 5. The engine twin (method)
scratch qeng.c + q.py: a C port of the solo kind-2 race (QRulesV1 tick,
stateHash/nnObserve, the in-race row cache, epsPick/bestTie on
mixSeed/pseudoRandom) and the TD pass (BrainLearner.actionReward incl. the
kinds-0-2 off-by-one credit and final-flag hitWall, QBrainLib.trainStepMLP
Q8.8 with clamps), plus breedBrains/initModel. BYTE-EXACT: weights after 480
training races on the 2026-09-29 dumps, test/TwinParitySim.t.sol (weights +
per-race eval steps), and test/CampaignPathSim.t.sol — 193 PROBE lines + the
LIFE/TRIAL/DONE lines of a full W1 -> W2 product path identical to chain.py's
(the gate's seeds, pools, review, rehearsal and alpha included). ~40 us per
race: every statistic above is 60-180 seeds per line per arm.

## 6. W3 / W4: promotion (owner ruling #4)

On chain: `setBrainSpec(world, 3, mask)` — `_bud` promotes the budded kind-2
brain to kind 3 in place (engine.promoteHeads: trunk + movement columns
byte-exact, verb columns 0) and training runs with nnTrainMask = mask
(W3 0x100 JUMP, W4 0x0F0 strafe-fire), so driving is preserved EXACTLY.

**W2-certified buds cannot certify W3/W4 — measured, and why.** W2's venturi
training overwrites the flow driving: all 114 W2-certified twin buds drive 0
of 16 W1 Trial draws within 1.3x (W1-certified: median 15/16). A head-only
mask then FREEZES that broken driver. A W2 curriculum that carries a W1 rung
(rehearsal + review of flow draws) graduated 0-1 of 115 buds: venturi and
flow do not coexist in one NN under this TD (probe-first and a floor-15 eps
restart did not help). Content changes shipped:
- W3/W4 moved onto the FLOW family (FlowTracks KIND_HJ1/HJ3/HTRIAL: a full
  hurdle row mid-stride; KIND_CJ1/CW/CTRIAL: a fast-lane crate, crate walls)
  so a W1 driver's frozen movement already reads them;
- W3/W4 branch in from a W1-certified bud (budFromBud accepts any certified
  source world — the campaign graph is W1 -> {W2, W3, W4}, not a chain).
Measured W1 -> W3/W4 certification on chain: §6.1.

### 6.1 W4 Shooting (strafe-fire head only, 0x0F0) — certifies
W1-certified buds promoted into W4 graduate R0 + CJ1 + CW and certify the
pooled Trial (lead-in + one crate / crate-wall junction, 7 of 8 within 1.3x)
on chain: per-line numbers in the table below (CampaignPathSim, W1 -> W4).
Gas: kind-3 races cost ~125-150k gas per tick (the 9-head forward pass every
tick, legality scans): a 2-junction verb Trial measured 35.6-37.6M, so verb
Trials are ONE junction (19.9-21.6M) and the verb probe is 4 + 4 races
(<= 22.5M).

| line | W1 -> W4 buds (seeds 0, 1) | certified | training races in W4 | Trials to certify |
|---|---|---|---|---|
| ladder | 2 | 1 (seed 1 graduated every rung, failed 5 Trials) | 176 / 48 | 2 / — |
| ring | 2 | **2** | 64 / 64 | 1 / 1 |
| balanced | 2 | **2** | 1,200 / 48 | 1 / 1 |

5 of 6 on chain (small sample: a kind-3 path costs ~3 min of forge per bud;
the twin does not model kind 3). Gas: Trial 19.1-22.2M; a passing probe
<= 23.4M; one failing probe with a 100-tick DNF measured 38.6M, so verb
worlds now run a 40-tick budget (every draw's optimum <= ~24 ticks, bars <=
36) and the pooled Trial stops once certification is impossible.

### 6.2 W3 Jumping (JUMP head only, 0x100) — does NOT certify (MEASURED, why)
test/JumpDiagSim.t.sol (a W1-certified NN, promoted, raised on R0 or on an
HJ1 draw, greedy + eps-4 evals every 32 races):
- mask 0x100 (JUMP head only): 0 finishes on R0 and on 4 HJ1 draws after 384
  races; W1 driving byte-exact (44/58/51/49 steps on 4 W1 Trial draws before
  and after). CampaignPathSim: 0 graduations in 2 lives x 800 races.
- WHY: the pre-hurdle cell is a dead end the W1 driver never saw; its frozen
  movement heads value it at 118.8k-132.6k (LEFT, into the wall, is the
  argmax). The JUMP head's TD fixed point there is reward(+2 cells) x 4096 +
  0.9 x the landing cell's value (~109k) = ~106k — below the movement heads,
  so greedy never jumps, however long it trains.
- mask 0x10F (movement + JUMP heads, features frozen): jumps in ~100 races
  (HJ1 4/4 by race 128) but W1 driving is destroyed at once (4/4 -> 0/4 W1
  Trial draws) — finding #19 again.
- Needed (owner / engine lane): seed the promoted verb head so a LEGAL jump
  wins at promotion (e.g. a positive JUMP bias; jump is only legal with a
  hurdle dead ahead, so "jump when you can" is the right prior), or W1
  content that teaches the dead-end observation a low value. W3 stays
  registered with the ruled 0x100 mask; its content is the flow hurdle
  family (road-vs-goo junction with a hurdle row, a lead-in Trial).
- UPDATE 2026-09-30 (research/dailies-difficulty.md §5.5): FIXED in the
  learner, not at promote time. A promote-time JUMP prior was measured and it
  is insufficient. Instead, kind-3 masked training
  (QBrainLib._senseRowsOnly) lets a frozen action's TD error train the
  verb-sense W1 rows, while the movement heads stay byte-exact. On
  CampaignPathSim, W1-certified buds certify W3 8/9 (48-96 races) and W4 9/9.

## 7. Sizes, tests
**Sizes** (`forge build --sizes`, via_ir): WorldCampaign 20,059 B runtime
(4,517 B under the 24,576 limit); CurriculumLib (external library: tile
hashes, the tile guard, pool packing, jump-aware optimalTicks) 3,716 B.

**Gas** (CampaignPathSim, on chain): W1 probe mean ~2.3M per race, worst
passing probe (6 + 8 review races) ~20.7M; W1 Trial ~20-22M (early exit
once 2 races miss); W2 Trial ~10.5-10.9M; verb worlds (kind 3, ~125-150k
gas per tick) Trial 19.1-22.2M, passing probe <= 23.4M under the 40-tick
budget. Everything fits one 30M block.

**Tests** (default profile):
- `test/WorldCampaignGate.t.sol`: the gate end to end against twin goldens
  (fixture `test/fixtures/gate-nn.json`): locked-rung probe steps/bars,
  graduation, rehearsal weight hash, review races, the pooled Trial
  (meanX10 461, certified), promotion to kind 3 with the head mask, admin
  guards (set-once, EVENT_COUNT refusal, owner-only, NoBud/NotGated).
- `test/FlowTracks.t.sol`: generator hashes pinned to the Python twin.
- `test/RegisterWorlds.t.sol`: W1 flow curriculum, W2 venturi gate, verb
  worlds, and the tile guard refusing a redrawn rung.
- Every suite that registers a world now uses a tile-distinct trial
  (WorldCampaign, WorldLoops, WorldDailyLoops, GenesisWiring, M5Chapter,
  MirrorChapter, RulesPinning, Treasury, WagerEscrow, FarmWorld).
- Sims (`FOUNDRY_PROFILE=sims`): CampaignPathSim (the real product path,
  log-for-log with the twin), TwinParitySim, JumpDiagSim.
- DemoParity 8/8 byte-exact; the demo gate UI is Playwright-verified with
  zero console errors (rung locks, probe modal, graduation, Trial).

## 8. Owner flags
1. **W2 memorizers ~15% are inherent** to the venturi family (§2.3). A
   multi-lesson W2 needs rings whose line choice is LOCALLY visible; my
   ring-in-flow prototype (entry corridor -> clockwise ring -> exit) was not
   learnable even by blank NNs in 1,600 races (0 finishes) — a content
   research item, not a bar.
2. **W2 erases W1 driving** (§6): the campaign graph should present W3/W4
   as branches of W1; a W2-certified bud is a venturi specialist.
3. ~~The Trial is not gated on graduation~~ RESOLVED 2026-10-02: the Trial
   is locked until every rung graduated (§11).
4. W1 fresh-probe retention is 93-94%; the remaining 6-7% certify the Trial
   but have lost one layout (§4.3).
5. **W3 does not certify with a JUMP-head-only bud** (§6.2): the frozen W1
   movement heads out-value any reachable jump value at the pre-hurdle dead
   end; unfreezing them destroys driving. Needs a promote-time verb prior
   (engine lane) or dead-end content in W1.
6. `test/DailyDifficultySim.t.sol` (merged from nice-fermat) does not
   compile (`WorldLoops.dailyGhostClaimed` no longer exists after the
   daily-ghost-wager rework); every sims run here skips it. Other lane.
7. `test/RegisterGhosts.t.sol::test_daily_races_the_imported_ghost` fails
   on the merged base (WorldLoops no longer emits `DailyGhostRun`).
   Not touched here; other lane.

## 9. Owner rulings 2026-10-02 — PRE-REGISTRATION (written before any run)

Rulings: (1) justify the probe 1.5x / Trial 1.3x 7-of-8 multipliers by a
sweep; (2) every rung must teach something the Trial tests, the Trial is
LOCKED until every rung graduated, rung-necessity ablation; (3) pets keep
earlier worlds: lineage rehearsal + a retention check on fresh draws of every
earlier certified world; (4) UI. Every number below is fixed BEFORE the runs
(commit order is the audit trail). Method: the exact on-chain protocol on the
byte-exact twin (scratch `cw/lab.py` = chain.py/path.py + the new mechanism;
verified log-identical to path.py on W1 before use), confirmed on chain
(CampaignPathSim) for the shipped values. All arms are NN kind 2 (kind 3 on
chain for W3/W4), all three Genesis starter lines.

### 9.1 Study A — multiplier sweep (ruling 1)
- Grid: probe multiple PM in {1.10, 1.20, 1.30, 1.40, 1.50, 1.75, 2.00};
  Trial multiple TM in {1.10, 1.15, 1.20, 1.25, 1.30, 1.40, 1.50}; Trial need
  TN in {6, 7, 8} of 8. Other gate constants fixed at the shipped values
  (probe 6 + review 8, greedy, rehearse 1 in 4, alpha 3,125 after the first
  graduation). PM changes training (graduation timing) so each PM is a
  separate run; TM/TN are applied post hoc to the recorded Trial races (the
  Trial is eval-only and its draws/seeds do not depend on the bar).
- Population: the documented player (train 16 / probe, CAP 800, 8 lives,
  <= 5 Trials, Trial LOCKED until every rung graduated), seeds 400-459 per
  line (never used before), W1 flow content as shipped.
- Per setting: certification rate per line; median / p90 training races;
  retention = certified buds passing a FRESH 8-draw greedy probe of EVERY
  rung family at the setting's PM (also reported at the 1.5x reference);
  overfitting gap = median over certified buds of (mean steps/opt on 32
  fresh draws) - (mean steps/opt on the 4 lesson tracks).
- Adversarial arms (engine-direct training, then the PRODUCT gate: up to 40
  probe attempts per rung in order, then up to 40 Trials only if every rung
  graduated): single-rung memorizers (each rung x 3 starter lines + blank NN
  x 25 = 400 brains, 2,400 races on that rung alone); BLIND (frozen
  starters + blank NN, 4 x 30); OFF-WORLD (starters trained 2,400 races on
  the W2 venturi rung 0, 3 x 30). Also reported, not constrained: the
  Trial-only pass rate of every arm with the lock OFF (40 attempts).
- OBJECTIVE: among settings with (a) every line certifying >= 90%,
  (b) product-gate memorizer pass <= 1% pooled, (c) BLIND <= 1%,
  (d) OFF-WORLD <= 1%, (e) retention >= 90% per line, maximize the
  min-over-lines certification; within 2 pp, prefer the lowest pooled median
  training races, then the smallest change from (1.5, 1.3, 7). If nothing is
  feasible: keep the shipped values, report the frontier, flag.
- Confirmation: the chosen setting on seeds 0-179 per line. PASS iff every
  line >= 90% certification and >= 90% retention; otherwise declared.

### 9.2 Study B — Trial lock + rung necessity (ruling 2)
- Mechanism: `trial()` on a gated world reverts `TrialLocked` unless every
  rung graduated (and, ruling 3, every lineage world is retained).
- Ablation: for each W1 rung i (J1, TURNS, J3, GOO), W1 with rung i and its
  probe pool removed (the rest linear, same pools/Trial, Study A's chosen
  gate), paired with the full curriculum on the same seeds (400-459 x 3
  lines). Measured: Trial certification (<= 5 attempts); retention per
  family INCLUDING the removed rung's family (fresh 8-draw probe at PM).
- Decision rule per rung, with dT = full - ablated pooled certification and
  dF = full - ablated retention of the removed rung's own family:
  - dT >= 5 pp: NECESSARY (keep);
  - dT < 5 pp and dF >= 10 pp: the skill is lost but the Trial does not
    notice -> EXTEND the Trial to test that family;
  - dT < 5 pp and dF < 10 pp: the rung teaches nothing the curriculum needs
    -> REDESIGN or CUT it.
  After any change the ablation is re-run on the revised W1 and every
  remaining rung must be NECESSARY.

### 9.3 Study C — cumulative skill across worlds (ruling 3)
- Mechanism (content-agnostic, opt-in per world `setRetention(world,
  priorEvery, retainRaces)`): a bud records its LINEAGE (the gated worlds its
  budFromBud chain certified); while it trains, 1 race in `priorEvery`
  replays a lineage world's lesson tracks (round-robin over every lineage
  world's rungs; the in-world 1-in-4 rehearsal keeps precedence on a
  collision); `retain(world, slot, prior)` races `retainRaces` greedy draws
  over the prior world's probe pools (rung round-robin), each within the
  prior world's probe bar, stopping at the first miss, and counts only once
  every rung of the current world graduated (weights are then frozen);
  `trial()` additionally requires every lineage world retained.
- Target: W1 -> W2 lineage certifies W2 >= 90% per line AND passes an
  independent fresh W1 probe (8 draws per family, PM bar) >= 90% per line;
  same for W1 -> W3 and W1 -> W4 (kind 3, on chain).
- PRIOR / PREDICTION for W1 -> W2 with the CURRENT venturi content: FAIL at
  every priorEvery in {2, 3, 4, 6, 8} (<= 10% reach both). Reason (alias
  analysis, scratch cw/al_w12b.py / al_var.py): the clockwise venturi policy
  needs RIGHT at the ring's top-left corner, an observation (wall up, wall
  left, road right, road down, all speed 1) that the flow policy needs DOWN
  for (the entry of a left fast lane); no reactive local policy drives both
  (27/27 venturi layouts hit it). Falsified if any priorEvery >= 90%.
- CONTROL (mechanism validation, NOT shipped content — W2 content is the
  other lane's): the same W2 with one speed-2 tile at (2,1) (the corner
  observation becomes distinct; 0 conflicts with the flow oracle on every
  layout). Prediction: with the best priorEvery, >= 90% certify AND >= 90%
  retain W1; without prior rehearsal (priorEvery 0) retention < 50%.
- W1 -> W3 / W4: priorEvery 0 (head-only masks freeze the movement columns);
  retainRaces set by gas (each retention race is capped at its bar).
  Prediction >= 90% retention; measured on chain, 3 lines x 3 seeds (small
  sample, declared).

### 9.4 Addendum (2026-10-02, design-vs-implementation audit items; written before these runs)
- Study B round 2 (declared in §9.2): the revised W1 (every rung the round-1
  rule marks CUT removed) is ablated again, same seeds 400-459 x 3 lines,
  same rule; every remaining rung must be NECESSARY (dT >= 5 pp). The revised
  W1 must also meet the Study A bar (every line >= 90% certification,
  retention >= 90%) on the confirmation seeds 0-179; otherwise the cut is not
  applied and the result is declared.
- M5 MirrorChapter (audit #3). Sims, on chain (the twin does not model the
  realm channel): 24 W1-certified twin brains (8 per line, confirmation run)
  loaded as pets, budded into the gated W1, the shipped M5 chapter registered
  on it. Measured: (i) exam pass rate untrained; (ii) after 64 flash-card
  races, exam pass rate and W1 retention (all four rung probes pass) vs the
  untouched control. Rule: if (i) >= 80% the flow curriculum already covers
  it -> RETIRE; if (ii) drops W1 retention by >= 10 pp -> it trains around
  the gate destructively -> RETIRE on gated worlds; otherwise keep it as an
  optional chapter but locked to the gate (refuse graduated/certified buds).
  Prior (ruling 2): the W1 Trial has no signposts, so a sign-reading rung
  cannot be NECESSARY for it; RETIRE is the expected outcome.
- Stop rule (audit #4): train() on a gated world refuses (ProbeDue) a 17th
  race on a rung since its last probe, and refuses switching rungs before
  probing the last-trained one. PROBE_DUE = 16 = the measured protocol, so
  every curriculum number above is unchanged by construction (the documented
  player already probes every 16 races).
- resumeTraining (audit #5): refused for graduated NN pets (Genesis
  starters are born graduated).
- Skill stacking guard (audit #12): per-world allowed sources
  (`setSources`); W3/W4 accept W1 sources only, until a lineage measurably
  carries W1 through W2 (Study C target met).
- EVENT_COUNT gate (audit #2): mechanism only here (content-agnostic): an
  EVENT_COUNT world may arm the gate; its probe races pass on events >= the
  gate's per-race minimum (probeMultBps reinterpreted); locks, review,
  rehearsal, alpha drop, the stop rule and the Trial lock apply unchanged.
  Arming W5/W6 needs fresh-draw pools (WorldFamilyGen families 5/6) and a
  measured minimum: that measurement is W5/W6 content work (the content
  lane is re-measuring W5) and is handed over, not claimed here.

### 9.5 Addendum 2 (2026-10-02, written after Study B round 2, before round 3)
Round 2 result (declared): removing BOTH rungs the round-1 rule marked CUT
(J1 and J3) fails the bar — W1 = TURNS + GOO certifies 79/89/89% per line on
seeds 0-179 (ladder below 90%), so per §9.4 that cut is NOT applied. J1 and
J3 are each redundant only because the other remains (they teach the same
junction-block traversal). Round 3 (pre-registered here): cut ONE of them.
Candidates W1a = J1, TURNS, GOO and W1b = TURNS, J3, GOO. For each, ablate
every remaining rung on the paired seeds 400-459 (dT >= 5 pp = NECESSARY)
and confirm on seeds 0-179 (every line >= 90% certification and >= 90%
retention at 1.5x on all four families). Among the candidates where every
rung is NECESSARY and the confirmation passes, pick the higher min-over-lines
certification on 0-179 (within 2 pp: fewer pooled median races). If neither
qualifies, keep the 4-rung W1 and declare. The chosen W1 then gets the
Study A adversarial arms (product gate, 40 probe + 40 Trial attempts) at
the shipped multiples.
Study C round 2 (declared): the CONTROL prediction (>= 90% with the corner
made distinct) is REFUTED: 0-3% at every priorEvery. An exploratory
joint-training run (scratch cw/joint.py: W1-certified parents, 1 600 races
alternating W2 venturi and W1 lessons 1:1) holds NEITHER world (W1 all four
families 0-1/24, W2 fresh 0/24 at every checkpoint): the conflict is not
the single aliased observation but interference between the two driving
conventions in one kind-2 NN under this TD.

### 9.6 Addendum 3 (2026-10-02, before the run)
Study B round 3 chose W1b = TURNS, J3, GOO (§11). Study A is re-run on W1b
with the SAME grid, population (seeds 400-459), arms and objective as §9.1
(W1b rung memorizers = TURNS, J3, GOO; the J1-trained arm is reported as an
extra adversary). Study C is re-run with W1b parents (W1b-certified buds of
the 0-179 confirmation) for priorEvery 0/2/4 + the no-retention baseline.

## 10. Results — Study A: the multipliers (ruling 1)

Twin, exact on-chain protocol with the Trial LOCK, seeds 400-459 x 3 lines
per probe multiple PM; Trial multiple TM / need TN applied post hoc to the
recorded Trial races. "mem (gate)" = rung memorizers that graduate every rung
on probes AND certify (the product rule, Trial locked); "mem (Trial only)" =
the Trial alone with the lock off. Retention = certified buds passing a fresh
8-draw probe of every family at PM. Overfit gap = median (fresh-draw steps/opt)
- (lesson-track steps/opt): about -0.01 everywhere (no overfitting signal: the
lesson tracks are the longest members of their families).

4-rung W1 (as pre-registered), TN 7 unless noted:

| PM | TM | cert ladder/ring/bal | retention | mem gate | mem Trial-only | blind | off-world | median races |
|---|---|---|---|---|---|---|---|---|
| 1.10-1.30 | any | 0 / 0 / 0 (no bud graduates J1) | — | 0 | 0.5-3.3% | 0 | 0 | — |
| 1.40 | 1.30 | 28 / 93 / 67% | 2-12% (100% at 1.5x) | 0.7% | 3.3% | 0 | 0 | 3,344 |
| **1.50** | 1.25 | 95 / 97 / 97% | 95-100% | 1.3% | 3.0% | 0 | 0 | 752 |
| **1.50** | **1.30** | **97 / 97 / 98%** | **95-100%** | **1.3%** | **3.3%** | **0** | **0** | **752** |
| 1.50 | 1.40 | 98 / 100 / 100% | 93-97% | 1.3% | 3.3% | 0 | 0 | 752 |
| 1.50 | 1.30, TN 8 | 92 / 85 / 92% | 95-100% | 1.3% | 2.8% | 0 | 0 | 752 |
| 1.75 | 1.30 | 92 / 97 / 98% | 98-100% (71-97% at 1.5x) | 2.8% | 3.3% | 0 | 0 | 608 |
| 2.00 | 1.30 | 92 / 97 / 98% | 98-100% (71-97% at 1.5x) | 2.8% | 3.3% | 0 | 0 | 632 |

W1b (TURNS, J3, GOO — the shipped W1 since §11), same grid:

| PM | TM | cert | retention | mem gate (TURNS/J3/GOO) | mem Trial-only | blind / off |
|---|---|---|---|---|---|---|
| 1.10-1.20 | any | 0 / 0 / 0 | — | 0 | 2-3% | 0 / 0 |
| 1.30 | 1.30 | 67 / 88 / 65% | 0% at 1.3x (98-100% at 1.5x) | 0.3% | 3.3% | 0 / 0 |
| 1.40 | 1.30 | 70 / 87 / 72% | 17-28% | 0.3% | 3.3% | 0 / 0 |
| **1.50** | **1.30** | **95 / 97 / 100%** | **95-98%** | **1.3% (0/0/4 of 100)** | **3.3%** | **0 / 0** |
| 1.50 | 1.40 | 100 / 100 / 100% | 93-95% | 1.3% | 3.3% | 0 / 0 |
| 1.75 | 1.30 | 90 / 98 / 92% | 98-100% (69-85% at 1.5x) | 3.0% | 3.3% | 0 / 0 |

**Verdict (pre-registered rule): NO setting is feasible** — the memorizer
constraint (<= 1%) binds everywhere certification is >= 90%. The memorizers
that pass are GOO-only (and, on the 4-rung W1, J1-only) brains that pass EVERY
rung's probe and then the Trial: GOO is the most composite lesson, and 4% of
2,400-race GOO drills come out as generalists. Removing them needs PM <= 1.4,
which collapses certification (the NN driver does not learn to take speed-2
lanes: certified buds drive J1/J3 fresh draws at 1.33-1.5x optimal, so any
probe below 1.5x fails the junction rungs). Per the rule the shipped values
STAY: **probe 1.5x, Trial 1.3x, 7 of 8**. They are now justified as measured
optima of the frontier: 1.5x is the tightest probe the NN line can graduate
(1.4x: 28-93%; 1.75x+ lets sloppier buds through — retention at 1.5x falls
to 69-85% and memorizers rise to 2.8-3.0%); 1.3x / 7 is the plateau edge
(1.25x: 92-97%; 1.4x adds +0-5 pp certification for no memorizer change).
OWNER FLAG: relaxing the memorizer bound to the measured floor (1.3%) would
select TM 1.4 (100% on W1b); the memorizer passes are capability, not track
memory (they pass every fresh probe).

## 11. Results — Study B: the Trial lock + rung necessity (ruling 2)

The LOCK is on chain (`TrialLocked` until every rung graduated and every
lineage world retained, gated worlds only; WorldCampaignGate pins it). With
the lock the documented player is unchanged (it always took the Trial after
the last graduation); the only change is that skipping the curriculum is no
longer possible — Study A's "mem Trial-only" column (3.3%) is what the lock
removed, down to the gate number (1.3%).

Rung-necessity ablation (twin, paired seeds 400-459 x 3 lines, PM 1.5, Trial
1.3x 7/8; dT = pooled certification lost; dF = fresh-family retention lost
for the removed rung's own family):

| curriculum | removed | cert l / r / b | pooled | dT | dF | verdict |
|---|---|---|---|---|---|---|
| round 1: J1, TURNS, J3, GOO | — | 58 / 58 / 59 of 60 | 97.2% | | | |
| | J1 | 57 / 58 / 60 | 97.2% | 0.0 | -1 | CUT/REDESIGN |
| | TURNS | 21 / 48 / 16 | 47.2% | 50.0 | 4 | NECESSARY |
| | J3 | 59 / 60 / 59 | 98.9% | -1.7 | 0 | CUT/REDESIGN |
| | GOO | 45 / 36 / 46 | 70.6% | 26.6 | 6 | NECESSARY |
| round 2: TURNS, GOO (J1+J3 cut) | — | 0-179: 79 / 89 / 89% | 86.1% | | | FAILS the bar -> not applied |
| round 3a: J1, TURNS, GOO | — | 59 / 60 / 59 | 98.9% | | | |
| | J1 | 52 / 50 / 56 | 87.8% | 11.1 | 2 | NECESSARY |
| | TURNS | 14 / 41 / 5 | 33.3% | 65.6 | 12 | NECESSARY |
| | GOO | 31 / 16 / 24 | 39.4% | 59.5 | 17 | NECESSARY |
| **round 3b: TURNS, J3, GOO (SHIPPED)** | — | 57 / 58 / 60 | 97.2% | | | |
| | TURNS | 12 / 15 / 11 | 21.1% | 76.1 | 11 | NECESSARY |
| | J3 | 52 / 50 / 56 | 87.8% | 9.4 | 4 | NECESSARY |
| | GOO | 40 / 45 / 44 | 71.7% | 25.5 | 11 | NECESSARY |

Confirmation on seeds 0-179: W1b certifies **179 / 180 / 175 (99.4 / 100 /
97.2%)**, all-family fresh retention 96 / 94 / 95%, median training races
592 / 272 / 1,136 (p90 1,552 / 432 / 2,544; the 4-rung W1: 1,568 / 384 / 848),
max lives 3 / 2 / 7; W1a (J1, TURNS, GOO) 94 / 100 / 97% -> W1b wins on the
pre-registered min-over-lines criterion. Reading: J1 and J3 teach the SAME
thing (junction-block traversal — not speed reading, which no NN line
learns, §10); either alone is necessary, both together are redundant. No rung
needed the "extend the Trial" branch (every dF < 10 pp where dT < 5 pp).
SHIPPED: W1 = TURNS, J3, GOO (WorldBuilder._buildW1; the J1 lesson and pool
stay BUILT so every later track id is stable).

## 12. Results — design-audit items (2026-10-02)

- **M5 MirrorChapter RETIRED on gated worlds** (test/M5FlowSim.t.sol, on
  chain, 24 W1-certified twin brains, 8 per line): exam passed 1/24
  untrained, 0/24 after 64 flash-card races; all four W1 rung probes still
  pass in 22/24 controls but 5/24 drilled buds — the chapter trains AROUND the
  gate (full eps arc, full alpha, no locks, no rehearsal) and destroys the
  driving the gate protects, while teaching nothing the W1 Trial tests (no
  signposts). Rule (§9.4) -> RETIRE. MirrorChapter now refuses gated worlds
  (`GatedWorld`, registration and training); RegisterWorlds no longer
  registers M5 on W1; M5Chapter.t.sol (a legacy world) is unchanged.
- **Stop rule**: `train()` on a gated world refuses (`ProbeDue`) a 17th race
  on a rung since that rung's last probe, and refuses switching rungs before
  probing the last-trained one; probing it (pass or fail) re-opens training.
  PROBE_DUE = 16 = the measured protocol, so every number here holds by
  construction; no rung can be trained more than 16 races past the probe that
  would have locked it.
- **resumeTraining** refuses graduated NN pets (Genesis starters are born
  graduated): budFromPet can no longer copy a retrained starter.
- **Skill-stacking guard**: `setSources` (owner, re-settable); W3/W4 accept W1
  sources only. Once a W2 lineage measurably keeps W1 (§13), W2 can be added.
- **EVENT_COUNT gate** (W5/W6): `setCurriculum` now accepts EVENT_COUNT
  worlds; their pools are tile-checked and packed without an optimal time,
  and a probe race passes on events >= the gate's per-race minimum
  (`probeMultBps`). Locks, review, rehearsal, the alpha drop, the stop rule
  and the Trial lock apply unchanged (test_event_count_gate). NOT armed on
  W5/W6 here: the per-race minimum must be measured on fresh WorldFamilyGen
  draws (families 5/6) against certified / memorizer / blind arms — W5/W6
  content work (the content lane is re-measuring W5). Hand-off: arm with
  `setCurriculum(w, pools, [], g)` where `g = WorldBuilder.gate()` with
  `probeMultBps = <measured minimum>`; the gate is set-once.

## 13. Results — Study C: pets keep earlier worlds (ruling 3)

Mechanism (on chain, content-agnostic, opt-in per world): `budFromBud`
records the source's LINEAGE (the gated worlds its chain certified);
`setRetention(world, priorEvery, retainRaces)`; training replays a lineage
world's lesson 1 race in priorEvery; `retain(world, slot, prior)` races
retainRaces fresh draws of the prior world's probe pools within ITS probe bar
(each race capped at its bar: same verdict, less gas) and is RECORDED only
once every rung of the current world graduated; the Trial needs every lineage
world recorded. WorldCampaignGate pins it against the twin (the retain steps
and bars, the prior-rehearsal weight hash vs its no-rehearsal counterfactual).
Armed: W2 (priorEvery 4, 8 races), W3/W4 (no lineage rehearsal — head-only
masks — 3 races; gas below).

W1 -> W2 (twin, the exact protocol: train/probe, then retain() <= 5 attempts,
a failed retention ends the life; 8 lives; every W1-certified bud of the
0-179 confirmation as parent; "keeps W1" = an independent fresh probe of
every W1 family, 8 draws each at 1.5x):

| W2 setting | 4-rung W1 parents: cert l/r/b | keeps W1 | W1b parents: cert | keeps W1 |
|---|---|---|---|---|
| no retention (the 2026-09-30 world) | 99 / 98 / 98% | **0%** | 98 / 97 / 97% | **0%** |
| retain gate, priorEvery 0 | 0 / 0 / 0% | 0% | 0 / 0 / 0% | 0% |
| priorEvery 2 | 0 / 0 / 0% | 0% | 0 / 0 / 0% | 0% |
| priorEvery 3 | 0 / 0 / 0% | 0% | | |
| priorEvery 4 (armed) | 0 / 0 / 0% | 0% | 0 / 0 / 1% | 0 / 0 / 1% |
| priorEvery 6 | 0 / 0 / 0% | 0% | | |
| priorEvery 8 | 0 / 1 / 0% | 0% | | |
| CONTROL: corner made distinct, priorEvery 0-8 | 0-3% | 0-2% | | |

Prediction (§9.3) CONFIRMED for the current venturi content: <= 3% at every
priorEvery; the target (>= 90% / >= 90%) is NOT met. Where it fails: buds
graduate every W2 rung in about half their lives and then fail retain() on
the first or second W1 draw (scratch cw/diagC.py: 0 of 120 retain calls
pass). The CONTROL refutes the single-observation explanation (§9.5): with the
aliased corner made distinct it is still 0-3%, and 1,600 races of 1:1
interleaved W1/W2 training hold neither world (W1 all families 0-1/24, W2
fresh 0/24): in one kind-2 NN under this TD the venturi ring convention
(drive up the west lane, around) and the flow convention (always down/east)
interfere. CONSEQUENCE (by the ruling): W2 cannot be certified with its
current content once retention is required — the W2 Trial stays locked for
every bud (the UI says why). The mechanism is content-agnostic; the W2 content
must share W1's flow convention (W3/W4 already do: §6). OWNER FLAG + hand-off
to the content lane: gate any new W2 family on (a) cw/alias.py over W1 ∪ W2
(0 conflicts) and (b) cw/joint.py (interleaved training holds both); then
re-run `studyC.py 4 8` and the on-chain path (I will re-run on request).

W1 -> W3 / W4 (on chain, kind 3, CampaignPathSim with RETAIN/KEEP lines):
the real product path (founder -> starter -> W1 -> budFromBud W3 / W4,
promoted kind 3), 3 lines x seeds 0-2, W1 with 8 lives, W3/W4 with 2 lives
(DEVIATION, declared: gas/time — a kind-3 life costs minutes of forge; the
2026-09-30 W3/W4 numbers used up to 8). After every rung graduated the player
runs retain(W1) up to 5 times (a failure ends the life); after certification
3 more retain() calls on fresh seeds are the independent "still drives W1"
check (KEEP).

| | W1 | W3 Jumping (from W1) | W4 Shooting (from W1) |
|---|---|---|---|
| certified (ladder / ring / balanced) | 3/3, 3/3, 3/3 | 2/3, 3/3, 2/3 | 2/3, 3/3, 3/3 |
| failures | — | 2 buds: no W3 rung graduation in 2 lives (curriculum, not retention) | 1 bud: curriculum (2 lives) |
| retain(W1) at the gate | — | 7/7 recorded at the first call | 7/8 at the first call; 1 bud (ladder seed 0) FAILED 5 retains in life 0 (its W4 training had eroded W1 driving) and was reborn — life 1 retained and certified |
| KEEP: fresh retain(W1) after certification | — | 21/21 | 24/24 |
| twin parity (W1 PROBE/LIFE lines) | 422 / 422 identical | (twin has no kind 3) | |

Reading: with the head-only masks W3/W4 keep W1 driving in 15/16 lives, and
the retention gate caught the one W4 life that did not (a strafe-fire head
can out-value movement on a flow corridor) — the mechanism is not
decorative even where the mask "should" preserve driving. Target (>= 90% per
line certifying AND retaining): retention of certified buds is 100% (15/15,
KEEP 45/45); certification per line is 67-100% on n = 3 with 2 lives — the
sample cannot establish 90%; the 2026-09-30 runs with more lives measured
W3 8/9, W4 9/9. Gas: retain() on a kind-3 bud 4.3-13.6M (3 bar-capped W1
draws); kind-2 W2 retain ~2.3M per race (8 races <= ~19M).
W2 -> W3/W4 is not open (sources = W1; no W2 bud can certify, above).

## 14. Sizes, gas, tests (2026-10-02)

- `forge build --sizes` (via_ir): **WorldCampaign 24,165 B** (411 B under
  24,576; was 20,059 — +4.1 KB for the lock, lineage/retain, stop rule,
  sources, EVENT_COUNT gate; `prereqsOf` removed and the pool copy moved to
  CurriculumLib.storePool to fit); CurriculumLib 4,012; PocketGP 24,164 (412
  under); MirrorChapter 7,101.
- Gas on chain (CampaignPathSim): W1b probe max 22.3-22.9M (TURNS draws are
  longer than the cut J1's); W1 Trial 20.1-21.5M; verb-world probes and
  Trials <= 24.6M; retain() as above. Everything fits a 30M block.
- Tests (default profile, sparse groups, all green): WorldCampaignGate 9/9
  (new: lock, stop rule, lineage rehearsal + retain twin pins, retain
  records/unlocks, sources, EVENT_COUNT gate); RegisterWorlds (W1b); Graduation
  / GenesisWiring (resumeTraining refused); M5FlowSim (sims: refusal + the
  legacy measurement); CampaignPathSim RETAIN/KEEP lines. DemoParity 8/8
  scenarios + world maze byte-exact.
- Twin (scratch cw/): lab.py (= chain.py + the Trial lock, lineage rehearsal,
  retain, full Trial recording), studyA/B/C, joint.py, gatefix3.py; verified
  log-identical to the chain (W1b path 422/422 lines; gate pins).

## 15. Owner flags (2026-10-02)
1. **W2 is uncertifiable under ruling #3** with its current venturi content
   (W1 retention 0-3% at every priorEvery, control included, §13). Options:
   flow-compatible W2 content (content lane; gate it with cw/alias.py +
   cw/joint.py), or un-arm W2 retention (one line in WorldBuilder._armSkills).
2. **The memorizer bound (<= 1%) is infeasible** at every multiple that
   certifies >= 90% (floor 1.3%: GOO-only drills that pass every probe, §10);
   shipped values kept. Relaxing it to the floor would select Trial 1.4x.
3. **No NN line learns speed-2 lanes** (fresh J1/J3 at 1.33-1.5x optimal):
   speed reading is neither taught nor tested; a learner/content item.
4. **W5/W6 gate not armed**: the mechanism is on chain; the per-race event
   minimum must be measured on fresh family draws (content lane).
5. W3/W4 certification per line on chain is 67-100% at n = 3 with 2 lives
   (§13); a full-lives re-measure is a long forge run (on request).
6. `prereqsOf` was removed for EIP-170 (all shipped curricula are linear).

## 16. W2 SPEED: a flow-convention speed world (content lane, 2026-10-02)

Owner rulings #1 (W2 memorizers ~0: real speed skills, every rung taught and
tested) and #3, plus the coordinator hand-off (W2 must be learnable ON TOP of
W1 under lineage retention). The full pre-registration log, with every
declared deviation, is in the content lane's scratch `w26/PREREG.txt`. The
harness `w26/lib.js` is line-identical to `cw/lab.py`: 383/383 log lines on
W1b + venturi with retention. It is also line-identical to on-chain
CampaignPathSim: 166/166 lines for (line 0, seed 13) through W1 -> W2 / W3 /
W4.

**Why W2 changed.** The venturi family had two problems. It was one lesson:
single-rung memorizers passed about 15% of the time (§2.3). Its ring driving
also erased W1 (§13). Zero-shot, W1-certified buds took a boost lane 0% of
the time when the other lane was road. They finished fast-vs-goo junctions
within 1.3x only 36-38% of the time. Speed-lane reading was a real skill
that W1 neither taught nor tested.

**Design.** `FlowTracks` kinds 11-13 (`sboost`, `sslick`, `strial`) use the
same keccak program stream and painter as W1 flow, with new junction
textures: 5 = boost / fast, 6 = boost / road, 8 = fast / goo. The last cell
of each boost lane is ROAD so that a speed-3 car cannot hop the spacer.
- **Rung 0 BOOST** (`KIND_SBOOST`, seed 18): a lead-in, then 1-2 boost
  junctions of stride 7 or 13.
- **Rung 1 SLICK** (`KIND_SSLICK`, seed 15): a lead-in, then two
  fast-vs-goo junctions.
- **Trial** (`KIND_STRIAL` v4): 16 pooled draws from seed 1000, 6 of 8
  within 1.3x. Each draw has a lead-in, 3-4 junctions and 1-2 jogs. One
  junction is a 13-stride boost / fast junction and one is a second boost
  junction. One is fast / goo. The rest are W1 textures.
- **Retention:** `setRetention(W2, 8, 8)`, i.e. rehearse 1 race in 8 and
  retain 8 W1 draws.
- **Oracle check:** a local policy over W1 + all W2 families plays 1.00x of
  optimal on every draw, so the families do not alias.
- **Layouts:** sboost 72, sslick 100, strial about 3,000.

**Calibration.** Rung order mattered under retention. On seeds 0-5 per line,
slick-first certified 9/18 at PE 4; boost-first certified 17/18 at PE 4 and
18/18 at PE 8. Three-rung variants certified 4-7/18. On seeds 6-39, PE 8
certified 97/102 with KEEP retain(W1) 282/291; PE 4 certified 94/102. An
overshoot / brake rung (even strides) was dropped because buds could not
learn it.

**Confirmation #3, on a never-used population (seeds 500-539).**

| criterion | result |
|---|---|
| C1 cert >= 90% per line | **39/39, 38/40, 38/40** (98 / 95 / 95%) PASS |
| CR W1 kept | KEEP retain(W1) 336/345 (97%); fresh W1 families 8/8: 111/115 PASS |
| C2 memorizers (BOOST-only, SLICK-only, 2,400 races) via the gate | 0 graduated, **0/1,440** certifications each PASS; Trial without the lock: 2/1,440 each |
| C3 OFF / BLANK / GEN | 0 PASS (Trial without the lock: OFF 1/1,440) |
| C4 transfer: 16 fresh STRIAL draws within 1.3x, median >= 12 | **9/16 FAIL** (trial pool 76% vs fresh 56%) |

Confirmations #1 and #2 were on the old 4-rung W1, without retention, with
Trial v1 / need 7. They failed C1-C3 and C1 respectively. They are
superseded but kept in PREREG.

**C4 diagnosis.** Certified buds take ROAD at boost-vs-road junctions whose
boost lane is on the EAST side, because lesson 18 has both boost lanes WEST.
A follow-up on calibration seeds 0-9 tried lessons with east-side boost
lanes. Seed 30 certified 24/30 (transfer medians 9/14/10). Seeds 46, 57 and
58 certified 4/30, 2/30 and 2/14. Inside the 8-life budget, buds do not
learn the east-side read. Seed 18 is kept (owner flag 1).

**Gas (CampaignPathSim):** W2 probe max 20.1M, W2 Trial 22.7M, retain()
<= 13.2M.

## 17. W3 / W4 v2: the verb must be used (owner ruling #2)

**Families.** These are FlowTracks kinds 14-21. Every obstacle spans the
route, so there is no detour.
- **W3 (hurdles).** `hrun` puts hurdle rows in straight runs. `hjunc` puts a
  hurdle row across both junction lanes. `hjog` puts a hurdle row inside a
  jog. `htrial2` composes a lead-in obstacle, junctions, jogs and descents.
- **W4 (crates).** The same four families with crate rows or crate walls:
  `crun`, `cjunc`, `cjog`, `ctrial2`.
- **Tick budget:** VERB_MAX_TICKS 40 for both worlds.
- **Layouts:** htrial2 1,053 (was 18); ctrial2 1,512 (was 36); hjunc 280;
  cjunc 276; hjog 28; cjog 60; hrun / crun 12 each.
- **Tests:** RegisterWorlds `_noRouteWithoutVerb` turns the verb tiles into
  walls on every Trial and probe draw and asserts there is then no route
  (`optimalTicks == max`).

**Rungs.** Each world has R0 plus two lessons: W3 `hjunc` 0 and `hjog` 1, W4
`cjunc` 0 and `cjog` 4. Probe pools come from the run, junction and jog
families. The Trial is 16 draws of the trial family, 7 of 8 within 1.3x.
Retention follows main's `_armSkills`: (0, 3), sources W1, no lineage
rehearsal under the head-only mask.

**Calibration (seeds 0-39 per line).** W3 certified 30/40, 34/40, 25/40. W4
certified 35/40, 36/40, 36/40.

**Held-out (seeds 300-339; pre-registration D1-D4).**

| | W3 | W4 |
|---|---|---|
| D1 cert >= 90% per line | **27/40, 30/40, 23/39 (68 / 75 / 59%) FAIL** | **32/40, 31/40, 36/39 (80 / 78 / 92%) FAIL** |
| KEEP retain(W1) / fresh W1 families 8/8 | 237/240 / 79/80 | 292/297 / 97/99 |
| fresh Trial-family draws (certified, median) | 15-16 of 16 | 16 of 16 |
| D2 OFF (W1-certified, promoted, untrained), BLANK, GEN via the gate + 40 grinds | **0** graduated, 0/1,200 certified, 0/1,200 Trials without the lock | **0**, 0, 0 |
| D3 single-rung memorizers (2,400 head-only drill races) via the gate | R0 6/30 buds, L1 10/30, L2 9/30 certify | R0 7/30, L1 3/7 (partial) |

**Reading the results.**
- **D2:** a W1-certified non-jumper or non-shooter fails every draw, as the
  ruling asked.
- **D3:** memorizers that certify score 13-16/16 on FRESH Trial draws. The
  drilled rung taught the verb: a heading-relative JUMP or FIRE
  generalizes. They did not memorize a track. Memorizers that do not
  certify never graduate the gate.
- **D1:** every failure is a bud that never graduates the rungs in 8 lives
  (6,400+ races). The verb head never wins at the pre-obstacle cell (§6.2,
  learner level). The lesson search on the old W1 topped out near the same
  rate (W3 about 24-25/30). This is owner flag 2.

**Gas.** W3 probe 12.4M, Trial 22.0M. W4 probe 18.1M, **Trial 25.4M**: over
the 24M per-call budget but under a 30M block (owner flag 3).

## 18. W5: EVENT_COUNT gate (owner ruling #3, coordinator hand-off)

The memo is research/w5-delivery-world.md (g). Code: `WorldBuilder._gateW5`.
- **Pools.** R0 probes 8 fresh porter corridors. Lane rung k probes 8 fresh
  4-stride lane ladders with that rung's on-fast pattern.
- **Event minimum.** `W5_MIN_DELIVERIES` = 2 per race, i.e. every item of
  the draw.
- **Tests.** RegisterWorlds `test_w5_w6_event_gates` checks the pools
  against the twin byte-for-byte via pool pins.

**Calibration.** On seeds 8-23 per line, MIN 2 certified 39/48 and MIN 1
certified 38/48. Neither reached the pick rule's 90% per line. MIN 2 was
picked as a declared deviation. With retention (PE 8, RR 8), certification
was 8/24, and prior-mode rehearsal also failed. W5 retention is therefore
**not armed** (owner flag 4).

**Held-out (seeds 300-319 per line).**

| criterion | result |
|---|---|
| cert >= 90% per line | 19/20, 18/20, **13/20** (95 / 90 / 65%): FAIL on balanced |
| transfer (Trial rule on 16 fresh ladders) | every certified bud passes **>= 15/16** (ungated: 63%) PASS |
| UNTR / BLANK / GEN / mem R0-L2 via the gate, 40 grinds | 0 graduated, 0 certified PASS |
| mem L3 | 1 of 18 certifies (0.9% of all memorizer attempts) |
| Trial without the lock | memorizers pass 26-40/40 in some buds: the single Trial track is memorizable, and the gate stops them |
| W1 kept (no retention) | 9/50 certified buds pass every fresh W1 family (flag) |

**Bar 14 still holds.** It sits above every non-reader control (§(g.1) of
the memo). A pooled EVENT_COUNT Trial (`setTrialPool` refuses EVENT_COUNT
today) is still the mechanism-lane recommendation.

## 19. W6: EVENT_COUNT gate

Code: `ContentBuilder._gateFarm`. The field rung probes 8 fresh farm fields,
drawn from WorldFamilyGen family 6 with seeds keccak("w6pool.r0", s).
`FARM_MIN_HARVESTS` = 4.

**Calibration (seeds 0-23 per line, no retention).** MIN 3 certified 72/72,
MIN 4 48/48 and MIN 5 0/48, so MIN 4 was picked by the rule. With retention,
MIN 3 certified 9/24 and MIN 5 2/24, so retention is **not armed** (owner
flag 4).

**Held-out (seeds 300-319).**
- **Certification:** **60/60 PASS**. Calibration seeds 0-9: 29/30.
- **Controls:** OFF, BLANK and GEN all 0.
- **Single-rung driller:** the "memorizer" drills the only rung, which is
  the curriculum without the probe stop. 3 of 18 certify through the gate
  (120/720 attempts). Without the lock it passes 400/720, so the single
  field Trial is passable by a field driller.
- **Transfer:** every certified bud reaches 4 harvests on 8 of 16 fresh
  fields and passes the Trial rule on 8-10 of 16. The uniformity suggests a
  family capacity ceiling, but no oracle check was run (flag).
- **W1 kept:** 1/60 (no retention).

## 20. Daily ghosts re-picked + dailies re-measured (owner rulings #4, #5)

**Protocol** (pre-registered; research/dailies-difficulty.md §6):
- **Race:** the registered family-draw daily. Solo S = `claimDaily` (bud
  eps 4). G = the wager head-to-head (bud eps 4 vs ghost eps 3), beat = the
  bud finishes first.
- **Pick:** on CALIBRATION days 20800-20809 with the calibration
  population. Candidates are 4 certified buds per line. Rule: ghost solo
  >= 80%, UNTR G <= 5%, OFF G <= 10%, then CERT G closest to 30%.
- **Confirmation:** on HELD-OUT days 20810-20829 with the held-out
  population.
- **Target band:** CERT G 20-40%, UNTR G <= 5%, OFF G <= 10%, CERT S
  >= 85%.

| world | ghost (cal CERT G) | CERT S / G | UNTR S / G | OFF S / G | BLANK S / G | verdict |
|---|---|---|---|---|---|---|
| W1 | ladder.1 (25.6) | 99.9 / **26.0** | 18.5 / 0.2 (starter) | 100 / 49.2 (W2-cert) | 0 / 0 | in band; OFF: see note 1 |
| W2 | ladder.2 (19.6) | 97.8 / **32.2** | **81.2** / 4.5 | 81.0 / 3.5 (W1-cert) | 0 / 0 | in band; solo is not skill (note 2) |
| W3 | balanced.2 (44.5) | 97.3 / **50.3** | 3.5 / 1.5 | 0 / 0 | 0 / 0 | ghost too easy (no candidate under 44%) |
| W4 | ladder.2 (fallback, 32.9) | 98.5 / **32.6** | 11.2 / **10.7** | 1.3 / **11.3** | 0.5 / 0 | UNTR / OFF over target (note 3) |
| W5 | balanced.5 (fallback, 26.5) | 100 / **28.6** | **73.2** / 6.2 | 13.5 / 0.3 (W6-cert) | 0 / 0 | in band; solo is not skill (note 2) |
| W6 | balanced.1 (29.3) | 99.6 / **43.7** | 10.7 / 4.7 | 9.7 / 1.3 (W5-cert) | 10.5 / 0 | G a bit above band (cal -> held drift +14) |

Per-line CERT G on held-out:

| world | line 0 | line 1 | line 2 |
|---|---|---|---|
| W1 | 26.1 | 25.9 | 26.0 |
| W2 | 31.9 | 32.5 | 32.1 |
| W3 | 50.9 | 48.5 | 51.7 |
| W4 | 35.2 | 31.1 | 31.5 |
| W5 | 30.0 | 26.9 | 28.8 |
| W6 | 49.8 | 43.3 | 38.0 |

Notes:
1. **W1's pre-registered OFF arm (W2-certified buds) is not off-world under
   ruling #3.** Every later-world bud RETAINS W1, so OFF G is high by
   design. The pick dropped the OFF filter for W1 only, a declared
   deviation.
2. **W2 and W5 solo dailies do not need the world's skill.** Untrained W1
   branch-ins finish 81% and 73% of them. The G race is what separates
   skill.
3. **W4: no candidate met UNTR G <= 5.** The fallback was the lowest UNTR G
   with CERT G in band. An untrained bud follows the ghost through crates
   the ghost shot, so the head-to-head leaks.
4. **W5: no candidate met UNTR G <= 5** (minimum 11.3 on calibration). The
   fallback was the lowest UNTR G; held-out UNTR G was 6.2.

## 21. Sizes, tests, owner flags (content lane, 2026-10-02)

**Sizes** (`forge build --sizes`, via_ir):
- `WorldFamilyGen.generate` is now a PUBLIC (linked) library function. With
  the W2-W4 families' FlowTracks programs inlined, WorldDailyMaze was
  26,843 B, over EIP-170.
- WorldDailyMaze is now **12,197 B** and the WorldFamilyGen library
  **15,518 B**.
- Unchanged: WorldCampaign 24,165 (411 B margin), PocketGP 24,164 (412),
  QRulesV1 23,930 (646), WorldLoops 21,540.

**Tests** (default profile, sparse groups):
- **FlowTracks** 2/2: 33 new twin pins for kinds 11-21. The demo mirror
  matches on 3,300 draws.
- **RegisterWorlds** 6/6. New tests: `test_w2_speed_gated`, the verb
  worlds' no-route-without-verb checks, and `test_w5_w6_event_gates` (pool
  pins = the twin).
- **RegisterGhosts**, **DemoParity** and the world-maze parity: see
  DEV-NOTES (2026-10-02 content lane).

**Owner flags (content lane):**
1. **W2 C4.** Certified W2 buds transfer to fresh Trial-family draws at a
   median of 9/16, because the east-side boost read is not learned (§16).
2. **W3 / W4 certification is 59-92% per line on held-out seeds**, short of
   90% at the learner level (§17). Untrained, blank and Genesis controls are
   0. Single-rung memorizers certify through the gate at 10-33% of buds,
   and they generalize the verb.
3. **The W4 Trial costs 25.4M gas** on chain (W4 probe 18.1M): over the
   24M budget, under a 30M block. **Closed 2026-10-04 (§26.6): <= 19.1M on
   chain (gas-only kernel + prologue cuts; no protocol change).**
4. **W5 / W6 lineage retention is infeasible** with the current content
   (8/24 and 9/24 certify with it), so it is not armed. Certified W5 / W6
   buds lose W1 (9/50, 1/60 keep every W1 family).
5. **W5 certification is 65% on the balanced line** (held-out). No event
   minimum reached 90% per line on calibration.
6. **The W5 and W6 single-track Trials are memorizable without the lock.**
   The gate is what stops memorizers. A pooled EVENT_COUNT Trial needs
   `setTrialPool` support (mechanism lane).
7. **W6 transfer is a uniform 8/16 fresh fields.** This looks like a family
   capacity ceiling but has not been verified by an oracle.
8. **Ghosts:**
   - W3 and W6 head-to-head beat rates are above the 20-40% band (50%,
     44%).
   - W4 and W5 ghosts are declared fallbacks with UNTR G 10.7% / 6.2%.
   - The W2 and W5 solo dailies do not need skill (UNTR S 81% / 73%).
   - W1's OFF arm is not off-world under retention.
   - **2026-10-04 follow-up** (research/dailies-difficulty.md §7): ghosts
     re-picked on the integrated tree; solo skill targets make every solo
     daily skill-selective (untrained <= 12.1% held-out); W1 / W2 / W6
     ghosts in band with untrained <= 5%; W3 42.6%, W4 untrained 9.9%
     (shared crates), W5 untrained 5.2% remain flagged.

## 22. Verb-head learning lane (2026-10-03) — PRE-REGISTRATION (written before any sweep)

Problem (§17, §18, §21 flags 2 + 5): W3 certifies 68 / 75 / 59% and W4
80 / 78 / 92% per line on held-out seeds 300-339; W5 balanced 65% (seeds
300-319). Every failure is a bud that never graduates the rungs in 8 lives.
This lane changes the LEARNER only (no content, no gate constant).

### 22.1 Diagnosis so far (exploratory, calibration seeds only — declared)
Twin `vl/` (= `w26/lib.js` on this worktree's demo/engine.js, plus a
variant engine with switchable learner knobs; knobs off = byte-identical
logs, checked on W3 line 0 seed 12).
- **W3 R0, the mechanism.** At the pre-hurdle cell the JUMP column's TD
  target is `progress(landing) + 0.9 x max q(landing)`, and the landing
  observation (hurdle behind, corridor ahead) is ALIASED with a W1 start
  cell: the frozen W1 driver values it at ~45-60 reward units, whatever the
  true return (a finish 2 ticks later, ~150+). So J converges to ~59 while
  the frozen movement values at the pre-hurdle cell, which only the shared
  verb-sense W1 rows can pull down, sit at 57-61: a tie that greedy
  resolves by noise (calibration line 0 seed 6: U 57, D 60, L 60, R 61,
  J 59 after 400 races). Across the 120 calibration buds the frozen margin
  `2 + 0.9 x V(landing) - max movement(pre-hurdle)` predicts certification:
  quartiles 14 / 22 / 25 / 28 of 30 certify.
- **Second failure shape (jog rung, hurdle at range 2):** the approach
  cell's movement values (trained only through the shared sense row) prefer
  turning back over stepping toward the hurdle (line 0 seed 12).
- **Third shape (not a verb problem):** a frozen W1 driver whose argmax at a
  non-verb observation is a wall (line 0 seed 17: "finish directly below in
  a 1-wide corridor" -> RIGHT, bounces forever after a correct jump). No
  verb-head learner can fix this with the movement heads frozen.
- **W5 balanced:** buds graduate R0 and then never graduate L0. The L0
  lesson has every item / deposit on the RIGHT; its probe pool randomises
  the sides; at a junction with the deposit adjacent on the LEFT the bud
  drives right (q L 29 vs R 33, calibration line 2 seed 2). The WORK-left
  input row was never trained on L0: a coverage hole, not a credit one.
- Single-seed exploratory trials: C1 (below) certified line-0 seeds 6, 11,
  16 in one life (were 0 in 8 lives); 12 and 17 still fail; C3 the same.
  D1 and D2 (below) graduated nothing new on W5 line-2 seeds 2, 4, 6.

### 22.2 Candidates (each a pure learner change, mirrored chain + demo)
Kind-3 masked training (W3 0x100, W4 0x0F0); G = the realised discounted
return of the race from step i, `G_i = r_i x 4096 + 0.9 x G_{i+1}` (the TD
target's own scale and rounding), accumulated in the reverse pass:
- **C0** shipped.
- **C1 lower-bound verb target**: a masked (trainable) verb column's TD
  target becomes `max(TD target, G_i)`. In a deterministic solo race any
  realised return is a lower bound on Q*(s, a) (optimality tightening), so
  the frozen, aliased bootstrap can no longer cap the verb's value.
- **C2 Monte-Carlo verb target**: the masked verb column's target is G_i.
- **C3 = C1 + the frozen-action sense-row steps also use max(TD, G_i)**.
Kind-2 EVENT_COUNT races (W5; W6 is the other EVENT_COUNT world):
- **D0** shipped.
- **D1 lower-bound event target**: full-TD kind-2 steps in an EVENT_COUNT
  race use `max(TD target, G_i)`.
- **D2 WORK reads as a goal**: route flag 7 decodes to the direction's
  FINISH column (d*7+3) instead of Normal (d*7+4), plus its WORK column.
Kinds 0/1, kind 2 outside EVENT_COUNT races, kind 4, and every eval race
are untouched by every candidate, so W1 / W2 are byte-exact by
construction (H5 checks it).

### 22.3 Populations, protocol, pick rule
- Product path as §17/§18 (`w26` harness, `exp.js`): W1-certified W1b
  parents, budFromBud, the documented gated player (train 16 + probe, cap
  800 per rung, 8 lives, retain(W1) <= 5x where armed, <= 5 Trials).
- CALIBRATION = PathSim seeds 0-39 per line (W3, W4) and 0-23 per line
  (W5). HELD-OUT = seeds 300-339 (W3, W4) and 300-319 (W5): the §17/§18
  held-out populations, so the comparison with the shipped learner is
  paired seed for seed; none of them is used for any design choice here.
- PICK (W3/W4, one learner for both): feasible = calibration certification
  >= 90% on every line of W3 AND W4 and KEEP retain(W1) >= 90% of calls.
  Among feasible candidates maximise the min over the 6 (world, line)
  cells; within 2 pp prefer C1, then C2, then C3 (smallest change), then
  the lowest pooled median training races. If none is feasible: take the
  best min-over-cells candidate if it beats C0 by >= 10 pp there
  (declared partial), else keep C0.
- PICK (W5): feasible = calibration W5 certification >= 90% per line AND
  W6 calibration (seeds 0-23, MIN 4) >= 90% per line; maximise the W5
  min-over-lines; else keep D0 and flag.

### 22.4 Held-out PASS criteria (the chosen candidate)
- **H1** W3 and W4 certification >= 90% on every line (target).
  PREDICTION: W4 PASS; W3 rises but the third failure shape (frozen W1
  driver, no verb state involved) may keep one line below 90%.
- **H2** W1 kept: KEEP retain(W1) >= 90% of calls, fresh W1 families 8/8
  for >= 90% of certified buds, AND every certified bud's greedy races on
  the 16 W1 Trial-pool draws are replay-hash-identical to its W1 parent's
  (movement heads byte-exact).
- **H3** OFF (W1-certified, promoted, untrained), BLANK, GEN via the gate
  path: 0 graduated-and-certified, lock-off grind 0 (10 per line per arm).
- **H4** single-rung memorizers (2,400 head-only drill races on R0 / L1 /
  L2; 10 per line per arm) via the gate: REPORTED, and every memorizer that
  certifies must pass >= 12/16 fresh Trial-family draws (a verb
  generalist, not track memory). PREDICTION: more memorizers certify than
  under C0 (a drilled verb generalises — §17 D3 — and C1 makes the drill
  converge).
- **H5** W1 and W2 untouched: the twin's W1 and W1 -> W2 path logs
  (seeds 0-9 per line) are line-identical under the chosen learner.
- **H6** ON CHAIN: CampaignPathSim W1 -> W3 / W4 under the mirrored
  Solidity learner reproduces the twin's PROBE / LIFE / TRIAL / DONE lines
  for the sampled seeds; verb probe / Trial gas reported against the 24M
  budget and the 30M block.
- **H7 (only if a D candidate is picked)** W5 held-out >= 90% per line;
  UNTR / BLANK / GEN / memorizers 0 via the gate; W6 held-out (seeds
  300-319) >= 90% per line.
- Invariants: DemoParity byte-exact, every runtime < 24,576 B, the default
  suite green.

### 22.5 Addendum 1 (2026-10-03, after the C1-C3 calibration, before any C4-C6 run)
Calibration so far (seeds 0-39 per line; C0 = the §17 calibration run):

| candidate | W3 l / r / b | W4 l / r / b | min cell |
|---|---|---|---|
| C0 | 30 / 34 / 25 | 35 / 36 / 36 | 62.5% |
| C1 | 38 / 39 / 38 | 36 / 34 / 34 | 85.0% |
| C2 | 38 / 39 / 37 | 35 / 38 / 38 | 87.5% |
| C3 | 38 / 39 / 38 | 33 / 34 / 36 | 82.5% |

No candidate is feasible (W4 < 90% on some line everywhere). Residual
failures classified (scratch `vl/classify.js`): (C) the frozen W1 parent
cannot drive the OBSTACLE-FREE R0 lesson or any of its probe-pool draws
(the "finish directly below in a 1-wide corridor" observation is a wall
bounce for it) — W3 3 buds, W4 4 buds, the same parents; no verb learner
can fix these with the movement heads frozen; (D) W4 buds that graduate
every rung and then fail all 5 Trials — C1 12, C2 5. Shape D cause: the
move-and-fire columns 4-7 are born at ZERO, so each must re-learn the
movement value of its own move from a few samples per race; the bud then
fires while moving the wrong way (e.g. fL into goo at the start, crate on
the right: fL 44 > fR 42 while the frozen R 39 > L 33) and misses the 1.3x
Trial bar on 5-8 of 16 draws. Exploratory (14 Shape-D calibration buds):
copying the movement columns into the fire columns at promotion certified
14/14 with C1 and 14/14 with C2.

New candidates, same populations, same pick rule:
- **FI (fire-column init)**: kind 2 -> 3 promotion copies the movement W2
  columns 0-3 into the move-and-fire columns 4-7 (JUMP 8 and the kind
  3 -> 4 DODGE column stay zero). Fire is legal only with a crate in the
  cone, so W1 driving stays byte-exact; the TD bootstrap max is unchanged
  wherever a movement value is >= 0.
- **C4 = C1 + FI**, **C5 = C2 + FI**, **C6 = FI alone** (ablation).
- Tie order within 2 pp (smallest change first): C1, C2, C6, C4, C5, C3.
- W5: D1 is retired on calibration (W5 4/24, 7/20, 2/16 vs D0 22/24,
  19/24, 18/24 — optimistic targets destabilise full-network TD). The D0
  failures stall on L1 or L0 in most lives: every lane lesson L0/L1 puts
  all work on the RIGHT while its probe pool randomises sides (a coverage
  hole; flagged to the content lane). D2's calibration decides W5.

### 22.6 Addendum 2 (2026-10-03, after the C4-C6 calibration, before any C7 run)
Calibration (seeds 0-39 per line):

| candidate | W3 l / r / b | W4 l / r / b | min cell | KEEP W1 |
|---|---|---|---|---|
| C4 = C1 + FI | 38 / 39 / 38 | 36 / 37 / 35 | 87.5% | 99 / 98% |
| C5 = C2 + FI | 38 / 39 / 35 of 37 | 35 / 38 / 36 | 87.5% | |
| C6 = FI | (C0-like, running) | **38 / 38 / 36** | | 98% |

Reading: W3's lever is the lower-bound target (C1), W4's is the fire
init (C6); the lower bound HURTS W4 (C1 36/34/34, C4 36/37/35 vs C6
38/38/36). Why: the JUMP column's bootstrap reads a cell reached by a
2-cell relocation the frozen movement net never made (aliased, ~45-60
whatever the truth), so only there is the realised return the better
estimate; a move-and-fire column's next state is an ordinary driving
state whose frozen value is sound, and lower-bounding it with returns that
exploratory moves improved over-values firing. W5: D1 (4 / 8 / 3 of 24)
and D2 (0 / 2 / 2 of 24) are RETIRED (both far below D0 22 / 19 / 18);
W5 keeps D0 and is flagged (coverage hole, §22.5).

New candidate (DECLARED post hoc — its per-world parts were measured
above): **C7 = lower-bound target on the JUMP column only (action 8) + FI.**
Under W3's mask 0x100 C7 trains exactly as C4; under W4's mask 0x0F0
exactly as C6, so its calibration is predicted to equal C4 on W3 and C6
on W4. It is RE-RUN on the calibration seeds anyway (implementation
check: the prediction must hold line for line). Pick rule unchanged; C7
enters the tie order after C6. If C7 is feasible and picked, the held-out
run (§22.4 H1-H6) follows on seeds 300-339 with this candidate only.

### 22.7 Addendum 3 — the PICK (2026-10-03, before any held-out run)
C7 re-run on the calibration seeds reproduced the prediction line for
line: W3 38 / 39 / 38, W4 38 / 38 / 36 (C4's W3 and C6's W4 exactly);
KEEP retain(W1) 340/345 and 328/336. Final calibration table:

| candidate | W3 l / r / b | W4 l / r / b | min cell | feasible |
|---|---|---|---|---|
| C0 | 30 / 34 / 25 | 35 / 36 / 36 | 62.5% | no |
| C1 | 38 / 39 / 38 | 36 / 34 / 34 | 85.0% | no |
| C2 | 38 / 39 / 37 | 35 / 38 / 38 | 87.5% | no |
| C3 | 38 / 39 / 38 | 33 / 34 / 36 | 82.5% | no |
| C4 | 38 / 39 / 38 | 36 / 37 / 35 | 87.5% | no |
| C5 | 38 / 39 / 37 | 35 / 38 / 36 | 87.5% | no |
| C6 | 30 / 34 / 25 | 38 / 38 / 36 | 62.5% | no |
| **C7** | **38 / 39 / 38** | **38 / 38 / 36** | **90.0%** | **yes** |

PICK (rule §22.3): **C7** — lower-bound JUMP target + fire-column init.
W5: D0 (unchanged). Implemented in QBrainLib (trainStepMLP9 `ret`,
returnStep, promote / promoteHeads), BrainLearner + TDLearner (the
reverse-pass return), demo/engine.js; the JS engine's weights equal the
twin variant's (weight digests after a fixed W3 + W4 training block).
Held-out run, exactly as §22.4, with the shipped JS engine (= C7):
W3 and W4 `cur` seeds 300-339 x 3 lines; arms off / blank / gen / mem0 /
mem1 / mem2 at 10 per line (seeds 300-309) through the gate; H2 adds the
replay-hash check of every certified bud vs its own life-start twin on the
16 W1 Trial-pool draws; H5 compares the W1 and W1 -> W2 twin logs of seeds
0-9 per line between the shipped and the C7 engine.

### 22.8 Held-out round 1 (C7, seeds 300-339) and addendum 4 (round 2 pre-registration)
**Round 1 result (twin, shipped JS engine = C7):**

| | W3 l / r / b | W4 l / r / b |
|---|---|---|
| shipped learner (§17, same seeds) | 27/40, 30/40, 23/39 (68 / 75 / 59%) | 32/40, 31/40, 36/39 (80 / 78 / 92%) |
| **C7** | **38/40, 39/40, 34/39 (95 / 98 / 87%)** | **36/40, 36/40, 33/39 (90 / 90 / 85%)** |

H1 FAILS on the balanced line of both worlds (declared; the controls and
H5 of round 1 are reported in §22.9). Failure shapes (held-out,
`vl/classify.js`): W3 — 3 shape C (frozen W1 driver cannot drive the
obstacle-free R0, 0 of 9 draws), 5 stuck on the jog rung; W4 — 2 shape C,
12 shape D (graduated, failed 5 Trials; the shipped learner had 18).
Shape D under C7 (calibration line 2 seed 26): at a crate dead ahead the
bud turns BACK (L 67 > fR 54 > R 59) and oscillates. The frozen movement
columns read h, and h at crate states moves whenever the cone-sense W1
rows (cols 28-30) train — by the frozen-action sense-row step and by the
fire steps — so the "frozen" driver's values at crate states drift. With
FI the fire columns already carry the movement structure, so the cone rows
are not needed for fire values.

**Round 2 candidate C8 = C7 + the cone-sense rows frozen**: kind-3 masked
training updates W1 rows of the hurdle senses (cols 31-32) only; the cone
rows (28-30) never train. W3 is unchanged by construction (no crate on a
hurdle track); W4 trains only its fire W2 columns. Exploratory (19
calibration buds incl. C7's four shape-D failures): 17/19.
- Calibration: W4 seeds 0-39 x 3 lines (W3 = C7 by construction, re-run
  on seeds 0-39 as the implementation check).
- PICK (round 2): C8 replaces C7 iff its W4 calibration min-over-lines is
  >= C7's (36/40) and its pooled W4 calibration is >= C7's (112/120);
  otherwise C7 stays.
- CONFIRMATION on a FRESH population never used here: PathSim seeds
  600-639 per line (the W1b twin path, regenerated and checked against
  the stored population), W3 and W4, the §22.4 criteria H1-H4 with the
  same arms (10 per line). Round 1 stays reported as is.

### 22.9 Round 1 controls, round 2 result, addendum 5 (round 3 pre-registration)
**Round 1 (C7, held-out 300-339), the rest of §22.4:**
- **H3 FAILS on W4: OFF certifies through the gate in 25 of 30 buds**
  (W3 OFF / BLANK / GEN 0/30 each; W4 BLANK 0, GEN 0 via the gate, GEN
  lock-off 42/1200). Cause: with FI an UNTRAINED promoted bud has
  q(fire+move d) == q(move d), the greedy tie-break fires half the time at
  every crate, so the verb is inherited, not learned. **C7 cannot ship.**
- H2 PASS: every certified bud's greedy races on the 16 W1 Trial-pool
  draws replay byte-identically to its own life-start weights (W3 111/111,
  W4 105/105; checked under the same car id — tie-breaks are seeded by the
  car id, which a first version of the check got wrong). KEEP retain(W1)
  326/333 and 313/315.
- H4 FAILS by its letter: 5 of 85 gate-certifying memorizers score < 12/16
  fresh Trial-family draws (W3 1/46, W4 4/39); for scale, 7 of 216
  curriculum-certified buds do too. Memorizers certify more than under
  the shipped learner, as predicted: W3 mem0/1/2 17/13/16 of 30 (were
  6/10/9), W4 7/16/16 of 30.
- H5 PASS: the W1 and W1 -> W2 twin logs of seeds 0-9 per line are
  identical (30/30) under the shipped and the C7 engine.

**Round 2:** C8 (cone rows frozen) calibrated W4 35/34/35 vs C7's
38/38/36 -> rejected by the §22.8 rule (W3 = C7, as predicted).

**Round 3 candidates (pre-registered here, before any run):** the fire
columns are born as their move MINUS A TOLL, so an untrained bud never
fires greedily: promotion copies the movement columns into 4-7 (FI) and
sets the frozen fire biases b2[4..7] = -toll (biases never train; every
later promotion and every bud copies them, so argmax stays preserved).
- **C9 = LB-jump + FI + toll 1 reward unit (4096 q-units)**;
- **C10 = LB-jump + FI + toll 8 reward units (32768)**;
- **C11 = LB-jump only** (no FI): its calibration is known by
  construction (W3 = C1 38/39/38, W4 = C0 35/36/36) and its untrained
  arms equal the shipped learner's (0) — the fallback.
- Exploratory (calibration): OFF 0/10 graduated, lock-off 0/400 at both
  tolls; the 19 hard W4 buds certify 16 (C9) and 14 (C10) vs C7 15.
- Calibration: W3 and W4 `cur` seeds 0-39 per line + OFF / BLANK / GEN
  (10 per line, gate path + lock-off grind) for C9 and C10.
- PICK: feasible = every line of W3 and W4 >= 90%, KEEP >= 90%, and
  OFF / BLANK / GEN: 0 certified through the gate AND lock-off 0 in both
  worlds. Max the min cell; within 2 pp prefer C9 (the smaller toll); if
  neither is feasible, C11.
- CONFIRMATION on the fresh population pre-registered in §22.8: PathSim
  seeds 600-639 per line (W1b path; regeneration matches the stored
  population 6/6; W1-certified 39/39/37), W3 + W4 `cur` and the six arms
  at 10 per line, H1-H5 as §22.4 (H2 car-id consistent).

### 22.10 Round 3 calibration result and the final pick (before the confirmation run)

| candidate | W3 l / r / b | W4 l / r / b | OFF / BLANK / GEN via gate (W3, W4) | lock-off |
|---|---|---|---|---|
| C9 (toll 1) | 38 / 39 / 38 | 34 / 37 / 34 | 0 / 0 / 0, 0 / 0 / 0 | 0 |
| C10 (toll 8) | 38 / 39 / 38 | 27 / 30 / 33 | 0 / 0 / 0, 0 / 0 / 0 | 0 |
| C11 (LB-jump only; known by construction) | 38 / 39 / 38 | 35 / 36 / 36 (= C0) | = shipped (0) | = shipped |

Neither C9 nor C10 is feasible, so the §22.9 rule picks **C11**. Reading:
once the fire columns must EARN their value (the toll), the fire-column
init no longer beats the zero init on W4 (C9 105/120 pooled vs C0 107/120)
— C7's W4 gain was the inherited, unlearned shooting the OFF arm exposed.
The shipped change is therefore the lower-bound JUMP target alone: W4
trains byte-identically to the previous learner (the JUMP column is never
legal on a crate track), W3 trains as C1. The fire-column init and its
toll are reverted (scratch patch `vl/c9_fi_toll.patch`).

CONFIRMATION (pre-registered §22.8 / §22.9): C11 = the shipped JS engine,
PathSim seeds 600-639 per line, W3 + W4 `cur` (40 per line) and the six
arms (10 per line), H1-H5. W4 is reported but is, by construction, the
previous learner's number on a fresh population.

### 22.11 Results — the shipped learner change (C11: lower-bound JUMP target)

**Certification, twin, the exact on-chain protocol** (the "previous" rows
are the previous learner on the SAME seeds — paired):

| population | world | previous l / r / b | **C11 l / r / b** |
|---|---|---|---|
| calibration 0-39 | W3 | 30/40, 34/40, 25/40 | **38/40, 39/40, 38/40** (95 / 98 / 95%) |
| held-out 300-339 | W3 | 27/40, 30/40, 23/39 (68 / 75 / 59%) | **38/40, 39/40, 34/39 (95 / 98 / 87%)** |
| **fresh 600-639 (confirmation)** | W3 | 29/39, 29/39, 18/37 (74 / 74 / 49%) | **34/39, 39/39, 35/37 (87 / 100 / 95%)** |
| fresh 600-639 | W4 | = C11 (trains byte-identically) | 33/39, 36/39, 31/37 (85 / 92 / 84%) |
| held-out 300-319 | W5 | 19/20, 18/20, 13/20 | unchanged (no W5 candidate survived) |

W3 median training races fell from 144-208 to 80-128. The 300-339 C11 W3
run was made after round 3 as a paired re-measurement (it equals C7's W3
bud for bud: the reverted fire init never changed a W3 outcome).

**Pre-registered criteria (§22.4) on the confirmation population:**
- **H1 FAILS**: W3 line 0 87.2% (34/39); W4 84.6 / 92.3 / 83.8% (W4 is
  the previous learner's). W3 failures by shape (`vl/classify.js`): line 0
  3 shape C + 2 jog-rung stalls, line 2 1 + 1. Shape C (the frozen W1
  parent cannot drive even the OBSTACLE-FREE R0 lesson or any of its 8
  pool draws — "finish straight below at the end of a 1-wide corridor" is a
  wall bounce for it) is outside any verb learner with the movement heads
  frozen; without those 4 parents W3 is 34/36, 39/39, 35/36.
- **H2 PASS**: every certified bud's greedy races on the 16 W1 Trial-pool
  draws replay byte-identically to its life-start weights under the same
  car id (W3 108/108, W4 100/100); fresh W1 families 8/8: 107/108, 99/100;
  KEEP retain(W1) 324/324 and 299/300.
- **H3 FAILS on this population, independent of the learner**: OFF
  certifies through the gate in W3 3/30 (lock-off 110/1200) and W4 1/30
  (64/1200); BLANK and GEN 0 via the gate (W4 GEN lock-off 21/1200). The
  previous learner gives the IDENTICAL counts on these seeds (OFF buds never
  train; re-run with the old engine): a few W1 parents value the verb cell's
  movements below zero, so the zero-born verb column wins untrained. On
  300-339 OFF was 0/30 in both worlds.
- **H4 PASS for W3** (35 gate-certifying memorizers, every one >= 12/16
  fresh Trial-family draws; mem0/1/2 10/10/15 of 30); W4 (previous learner)
  2 of 36 certifiers below 12.
- **H5 PASS**: W1 and W1 -> W2 twin logs of seeds 0-9 per line identical
  (30/30) under the previous and the shipped engine.
- **H6 PASS**: on chain (CampaignPathSim, FOUNDRY_PROFILE=sims), 6 paths
  (3 lines x calibration seeds 6-7, W1 -> W3 / W4): **501 / 501 log lines
  identical to the twin**, all 6 W3 buds certified — 4 of them (lines 0/1/2
  seed 6, line 2 seed 7) are buds the previous learner never certified in
  8 lives (twin). Gas: probe max 23.5M; W3 Trial 17.2-24.0M (the 24.0M is
  a failing attempt); W4 Trial up to 28.2M (the §21 flag; unchanged).
- Invariants: DemoParity 8/8 + world maze byte-exact; test/VerbLearning.t.sol
  pins the twin's R0 outcomes on chain (48 masked races -> jumps and
  finishes in 4 ticks; the previous learner DNFs there).
- Sizes (`forge build --sizes`, runtime B): BrainLearner 10,974 (+68),
  TDLearner 12,133 (+121); BrainStore 23,510, QRulesV1 23,930, WorldCampaign
  24,165, PocketGP 24,164, WagerEscrow 23,876 unchanged (all < 24,576).
- Default suite (sparse groups; files run one by one where the shared
  machine OOM-killed solc): 76 suites, 504 tests, 0 failed.

**Retired (measured, not shipped):** the lower bound on the fire columns
(C1/C3/C4 hurt W4), Monte-Carlo verb targets (C2/C5), fire columns born as
movement copies (C6/C7: W4 38/38/36 on calibration, but untrained buds then
SHOOT — OFF 25/30 through the gate; tolled C9/C10: no gain over the zero
init), frozen cone rows (C8), and for W5 the lower bound on event races
(D1: 4/8/3 of 24) and WORK-as-goal decoding (D2: 0/2/2 of 24).

**W5 (diagnosis, hand-off):** the balanced-line failures stall on the lane
rungs L0/L1. Both lessons put every item and deposit on the RIGHT (sides
`RRRR`), while every one of their 8 probe-pool draws has left-side work:
graduating L0/L1 demands a zero-shot WORK-left read that no lesson trains
(at a left deposit the bud drives right: q L 29 vs R 33). A learner cannot
create that experience; the fix is lesson coverage (content lane).

### 22.12 Owner flags (verb-learning lane)
1. **W3 >= 90% per line is not met on the fresh confirmation population**
   (87 / 100 / 95%; was 74 / 74 / 49%). The rest is mostly shape C — W1
   parents that cannot drive the R0 corridor's finish approach with frozen
   movement heads (content: end R0 / the hurdle-run family the way W1
   tracks end, or a W1 rung that teaches it) — plus jog-rung approach stalls.
2. **W4 is unchanged.** Its residual failures are mostly "graduated every
   rung, then failed all 5 Trials" (12 of 15 on 600-639, 18 of 20 on
   300-339; the rest shape C) — greedy 1.5x probes vs the eps-4 1.3x Trial; the documented player can neither train after graduating nor
   rebirth after failing Trials. A gate/protocol decision, not a learner one.
   The fire-column init lifts W4 only by making shooting free — kept out.
3. **W5 balanced is unchanged**: lesson coverage hole (above) — content lane.
4. **OFF is not 0 on every population** (600-639: W3 3/30, W4 1/30) under
   any learner: zero-born verb columns beat negative frozen movement values.
   A verb-column toll removes it (C9/C10: OFF 0, lock-off 0) but costs W4
   certification; owner call.
5. **Memorizers certify more often** with the better learner (W3 300-339:
   17/13/16 of 30 vs 6/10/9) and they are verb generalists (>= 12/16 fresh
   Trial draws on 600-639). "Memorizers ~0" and "the verb is learned
   reliably" pull against each other when one rung teaches a
   heading-relative verb.
6. The W3 daily ghost and the W3 daily CERT G band were measured on
   previous-learner populations (ghost brains themselves are unchanged).
7. Kind 4 (dodge) is untouched: the lower bound applies to kind 3's JUMP
   column only.

### 22.13 Declared deviations
- Diagnosis and single-seed trials ran on calibration seeds before the
  §22 pre-registration (§22.1).
- Candidates C4-C11 were added in addenda after earlier calibration
  results; each addendum was committed before its own runs. C7 was
  declared post hoc from measured parts (and re-run: identical).
- Round 1 confirmed C7 on the §17 held-out population (300-339); it failed
  H1 and H3, so rounds 2-3 confirmed on a never-used population (600-639).
  The C11 W3 run on 300-339 is a paired re-measurement made after round 3.
- H2's first implementation raced the twin under a different car id
  (tie-breaks are seeded by the car id) and under-counted; fixed and
  re-checked for round 1 (111/111, 105/105) before round 3.
- The arms ran at 10 per line (as pre-registered); W5 had no candidate
  survive calibration, so no W5 held-out run was made; W4 in the
  confirmation is, by construction, the previous learner.
- On chain: 6 paths on calibration seeds 6-7 (log identity with the twin);
  the twin carries the statistics.

## 23. W5 / W6 rebuilt on the flow convention, lineage retention armed (lane w5w6-flow, 2026-10-03) — PRE-REGISTRATION

Written before any calibration-grid or held-out run of this lane (commit order
is the audit trail). Owner ruling: build on each world; pets must keep W1.
Harness: scratch `w56/` = the W2-W6 harness `w26/lib.js` (line-identical to
`cw/lab.py` and to CampaignPathSim) + a pooled EVENT_COUNT Trial + the W5/W6
flow generators (`fgen.js`) + the candidate engine rules below, pointed at this
worktree's `demo/engine.js`.

### 23.1 What the prototyping found (exploration, declared; calibration seeds 0-2 only)
- Shipped W5 (lane ladders) with retention PE 8 / RR 8: lives fail rung
  graduation (lane rungs L1-L3 never pass the review) and, when every rung
  graduates, retain(W1) fails on the FIRST W1 draw (3 buds, 0 retains passed).
- Shipped W6 (the field) with retention: the field graduates in 100-700 races,
  then retain(W1) fails on the first W1 draw every time.
- A W5 prototype on flow tracks (lead-in, an item and a deposit on the heads of
  two fast/road junction lanes, a jog; the Trial adds an unlit W1 junction)
  certified 3/3 and 8/9 buds with retention ARMED (PE 8, RR 8), KEEP 24/24,
  every certified bud 8/8 on every fresh W1 family, fresh Trial draws 15-16/16.
  Its lives fail the same two ways as above, less often.
- W6 on flow tracks did not learn at all until two problems were fixed (both
  prototyped in demo/engine.js, to be ported to QRulesV1 + the learners if
  adopted):
  1. **The EVENT_COUNT idle tail.** A farm race never finishes, so every race
     ends in ~20-30 ticks of bumping at the anchor; the NN learns to oscillate
     in corridors and loses W1 (the same pathology the 2026-09-30 CARRY WORK
     DONE rule fixed for W5). Candidate rules: **HARVEST WORK DONE** (an
     EVENT_COUNT car that harvests the field's last plot is done, like CARRY
     WORK DONE) and **EVENT_COUNT PARK** (an EVENT_COUNT car that reaches the
     finish anchor ends its race there with NO finish bonus — only WORK DONE
     earns the bonus).
  2. **Anti-flow aliasing.** Harvest needs a revisit, i.e. a move against the
     flow. Pockets entered against the flow (north / west) or exited onto an
     east corridor (south pockets) alias W1 observations: the south pocket's
     post-harvest mouth (road W / E / S, wall N -> EAST) is the W1 merge-row
     centre (-> SOUTH); trained buds then oscillate on every W1 merge row
     (traced). Depth-1 **EAST pockets beside down runs** (ripenTicks 1) avoid
     it: entry is lit (WORK column), the exit is a dead end W1 never shows, and
     the post-harvest cell (road N / S / E, wall W -> SOUTH) occurs nowhere in
     W1. Prototype (lesson: lead-in, maybe a W1 junction, a run with two east
     pockets; Trial: lead-in, two W1 junctions, a jog and two east-pocket runs,
     shuffled): 3/6 certified with retention, KEEP 8/9.

### 23.2 Design search (CALIBRATION population only)
Population: W1b-certified buds of PathSim seeds 0-39 per line
(`w26/pop/calib.json`). The design search uses seeds 0-23 (up to 8 per line
per candidate); the pick is then re-run on seeds 24-39 as a calibration check.
Candidates: the engine rules (none / WORK DONE only / WORK DONE + PARK), the
rung families, lesson seeds and order, priorEvery in {4, 8} (retainRaces 8),
the per-race event minimum, the tick budget, the Trial need. Every candidate
runs the documented player with retention ARMED (8 lives x 800, retain(W1) <= 5
per life, <= 5 Trials). PICK RULE: the candidate with the highest
min-over-lines certification; within 2 buds of it, the higher KEEP pass rate,
then the fewer median training races. A candidate that needs an engine rule
adopts it for every EVENT_COUNT world (rules v1 changed in place, nothing is
deployed; DemoParity must stay byte-exact).

### 23.3 Held-out confirmation (written now; the numbers do not move)
Population: PathSim seeds **700-739** per line, W1 path generated for this
study (never used by any lane). Arms per world (W5 and W6 separately), W1 ->
Wx on the product path with retention armed:
- **K1 certification >= 90% per line** (of the W1-certified parents).
- **K2 keeps W1 >= 90% per line**: >= 90% of KEEP retain(W1) calls pass AND
  >= 90% of certified buds pass an independent fresh probe of every W1 family
  (8 draws per family, greedy, within 1.5x).
- **K3 controls ~0 through the gate** (probe each rung <= 5 attempts in order,
  retain(W1) <= 5, then 40 Trial attempts), 8 buds per line per arm:
  single-rung memorizers (2,400 drill races on one rung, every rung), OFF
  (W1-certified branch-in, untrained), BLANK (random kind 2), GEN (Genesis
  starter budded in): certify in <= 1% of attempts per arm, pooled over lines.
  The Trial grind with the lock OFF is reported, not judged.
- **K4 fresh-draw transfer (reported)**: certified buds on 16 fresh
  Trial-family draws (eps 4, the per-race minimum): median per line.
- **K5 chain**: CampaignPathSim W1 -> W5 / W6 for >= 1 seed per line,
  log-identical to the twin; probe, Trial and retain gas < 24M per call (a
  call over 24M but under a 30M block is declared, not failed).
A world that fails K1 or K2 on held-out ships with the measured numbers and an
owner flag; it is not re-tuned on the held-out seeds.

### 23.4 Addendum (written after the calibration search, BEFORE any held-out run)
Calibration search done (seeds 0-7 per line unless noted; all with W1 lineage
retention ARMED: rehearsal 1 in 8, retain 8 W1 draws; pick rule s23.2):

| W5 candidate (rungs; Trial DTRIAL, >= 1 delivery, 6 of 8, 44 ticks) | cert l / r / b | KEEP retain(W1) | fresh W1 all families |
|---|---|---|---|
| DSLOW, DFAST | 8 / 7 / 5 of 8 | 56/60 | 16/20 |
| DFAST, DSLOW (order) | 0 / 0 / 1 | | |
| DSLOW, DFAST, PE 4 | 6 / 4 / 2 | 28/36 | 8/12 |
| DSLOW only | 5 / 8 / 5 | 42/54 | 9/18 |
| DSLOW, DLANE (shipped in §24; NOT the rule's pick, see §25) | 8 / 8 / 8 | 54/72 | 14/24 |
| **DSLOW, DLANE, DTRIAL (the §23.2 rule's pick, shipped from §25)** | **7 / 7 / 6** | **53/60** | 14/20 |
| DSLOW, DFAST, DTRIAL | 4 / 7 / 3 | 38/42 | 10/14 |

| W6 candidate (FFIELD rung "fe5", FTRIAL "ft6" Trial, >= 2 harvests, 6 of 8, ripen 1, 44 ticks) | cert l / r / b |
|---|---|
| harvest 25 | 5 / 5 / 1 of 8 |
| **harvest 60 (PICKED)** | **4 / 5 / 4** |
| harvest 100 | 4 / 7 / 3 |
| harvest 60, PE 4 | 0 / 6 / 2 |
| harvest 60, FTRIAL as the rung | 4 / 5 / 0 |
| harvest 60, rungs FFIELD + FTRIAL | 2 / 4 / 3 |
| (seeds 0-3) harvest 150 / 200 | 5 / 6 of 12 |

Other W6 designs measured on seeds 0-3 (12 buds each), every one at or below
the pick: east pockets without the W1 junction (5-8/12), west pockets (3/12),
north pockets (0/12), goo-backed pockets (0-2/12), loop pockets P/Q (0/12 in
four settings), plots ON the route with a step-back harvest (0/12); the engine
variants PARK (no bonus) 1-5/12, PARK with bonus 1/12, the EVENT_COUNT anchor
masked in the observation 5/12, W1 rehearsal under the W1 mode 2-7/12, EV
training at the world tick budget 2/12. Engine rule adopted: **HARVEST WORK
DONE** only (EVENT_COUNT PARK measured worse for W5: 9/12 vs 11/12, and not
better for W6). A post-graduation "W1 refresher" (train lineage lessons until
retain() passes) was measured too and is NOT adopted: W5 14/24, W6 6/24 (buds
that refresh W1 lose the world skill and fail the Trial).

Calibration check of the picks on seeds 24-39 (16 per line):
W5 16 / 16 / 14 of 16 certified, KEEP 110/138 (80%), fresh W1 all families
29/46 (63%); W6 6 / 13 / 0 of 16, KEEP 51/57, fresh W1 16/19.
PREDICTION for the held-out run (s23.3): W5 passes K1 and fails K2 (W1 kept
~65-80%); W6 fails K1 (~40-50%). The held-out numbers are reported as measured.

## 24. Results — W5 / W6 on the flow convention, retention armed (lane w5w6-flow, 2026-10-03)

Pre-registration: §23 (commit 88cc843a) and the §23.4 pick addendum (commit
8c3281de), both committed before the held-out run.

> **Superseded for W5 by §25 (2026-10-04).** The W5 config measured below
> (DSLOW, DLANE) is NOT the §23.2 rule's pick; the rule picks DSLOW, DLANE,
> DTRIAL (§25.1). The W5 numbers in this section stay as measured for the
> DSLOW, DLANE config; W5 now ships the rule's pick, measured in §25. W6 is
> unchanged. Harness: the twin
(`w56/`, byte-exact `demo/engine.js` with this lane's engine rule), checked
log-for-log against CampaignPathSim (K5 below).

### 24.1 What shipped
- **W5 Delivery.** Rungs are two FlowTracks lessons, DSLOW then DLANE (seed
  0 each): a lead-in, an item junction and a deposit junction, each item /
  deposit on the HEAD of one lane of a fast / road junction (DSLOW: the slow
  lane; DLANE: either lane), maybe a jog. Probes use the shared gate (6 races
  on the rung's 8-draw fresh pool + 8 review races), >= 1 delivery per race.
  The Trial is POOLED: 16 DTRIAL draws (an item junction, a deposit junction,
  one unlit W1 junction, 1-2 jogs), >= 1 delivery in 6 of 8. 44 ticks. Sources W1 only; W1 retention
  armed (rehearsal 1 in 8, retain 8 W1 draws).
- **W6 Farm.** One rung, the FFIELD lesson "fe5" (a lead-in, a W1 junction,
  maybe a jog, a down run with two 1-cell plot pockets EAST of it). Probes
  use the shared gate on an 8-draw fresh FFIELD pool, >= 2 harvests per race.
  The Trial is POOLED: 16 FTRIAL draws "ft6" (a lead-in, a W1 junction, a
  pocket run, a jog, a pocket run), >= 2 harvests in 6 of 8. ripenTicks 1, harvestReward 60, 44 ticks,
  team scoring with individual credit (unchanged). Sources W1 only; W1
  retention armed (1 in 8, retain 8).
- **Mechanism.** `WorldCampaign.setTrialPool` accepts EVENT_COUNT worlds:
  `multBps` is the per-race event MINIMUM (the probe gate's convention) and
  the pool draws are packed without an optimal time. A pooled EV Trial race
  is within its bar when its event tally >= the minimum. WorldCampaign is
  24,125 B (451 B margin).
- **Engine rule (rules v1 changed in place, nothing deployed): HARVEST WORK
  DONE.** An EVENT_COUNT car that harvests the field's last plot is done:
  it stops like a finisher and earns the finish bonus, the twin of CARRY
  WORK DONE. It removes the idle tail that taught W6 buds to oscillate.
  `QRulesV1.fieldDone`, mirrored in `demo/engine.js`; DemoParity stays
  byte-exact (the plot scenario included).
- **Dailies.** WorldFamilyGen families 5 / 6 draw FlowTracks DTRIAL / FTRIAL
  (the W5 / W6 Trial families); the daily tick budget is 44 for both (was 60 /
  30). The lane-ladder generator `laneLadder` stays (DemoParity's carry
  scenario races it).

### 24.2 Held-out (seeds 700-739 per line, never used before)

| criterion | W5 ladder / ring / balanced | W6 ladder / ring / balanced |
|---|---|---|
| **K1** certification >= 90% per line | 39/40, 40/40, 37/39 (97.5 / 100 / 94.9%) **PASS** | 22/40, 26/40, 6/39 (55 / 65 / 15%) **FAIL** |
| **K2a** KEEP retain(W1) calls passed | 94/117, 101/120, 67/111 (80 / 84 / 60%) **FAIL** | 36/66, 68/78, 6/18 (55 / 87 / 33%) **FAIL** |
| **K2b** certified buds passing every fresh W1 family | 27/39, 33/40, 16/37 (69 / 83 / 43%) **FAIL** | 11/22, 22/26, 1/6 (50 / 85 / 17%) **FAIL** |
| **K4** fresh Trial-family draws (median of 16) | 16, 16, 16 | 15, 16, 15 |
| median training races, all parents (§25.6: the label was "certified buds"; certified-only W5 864 / 304 / 848) | 1,120 / 304 / 864 | 2,672 / 1,200 / 4,176 |

The balanced line has 39 parents because one balanced W1 path (of 40) does
not certify W1. Before this lane (§18 / §19, old content, no retention):
W5 kept every W1 family in 9/50 certified buds (18%) and W6 in 1/60 (2%).
Now W5 keeps 76/116 (66%) and W6 34/54 (63%).

**K3 controls through the gate** (8 buds per line per arm, every rung probed
<= 5 attempts in order, retain(W1) <= 5, then 40 Trial attempts; pooled over
lines, 960 attempts per arm):

| arm | W5: rung 1 / all rungs / retained / certified attempts | W6: rung / retained / certified attempts | lock OFF (reported) W5 / W6 |
|---|---|---|---|
| memorizer, rung 1 (2,400 drill races) | 5 / 1 / 1 / **35 (3.6%) FAIL** | 4 / 0 / 0 (0%) | 53 / 142 of 960 |
| memorizer, rung 2 (W5 only) | 7 / 0 / 0 / 0 | — | 35 |
| OFF (W1-certified, untrained) | 11 / 0 / 0 / 0 | 0 / 0 / 0 | 167 / 0 |
| BLANK (random kind 2) | 0 / 0 / 0 / 0 | 0 / 0 / 0 | 0 / 0 |
| GEN (Genesis starter) | 0 / 0 / 0 / 0 | 0 / 0 / 0 | 0 / 0 |

- The one W5 control that certifies is a DSLOW driller (ladder line, seed
  707). It graduated DLANE's fresh probes without training on DLANE, kept W1
  (retain passed) and passes the pooled Trial, whose draws it never trained
  on, in 35 of 40 attempts. It learned the skill from one lesson rather than
  memorizing a track. By the pre-registered letter K3 fails on W5 (3.6% >
  1%).
- W6: four field drillers graduate the rung, and retain(W1) stops all four
  (their W1 is gone). Without the lock (lock OFF), the W6 drillers pass the
  pooled Trial in 142 of 960 attempts, so retention is what gates them.
- W5 OFF: untrained W1 branch-ins pass DSLOW's probes in 11 of 24 buds and
  the pooled Trial (lock OFF) in 167 of 960 attempts; the >= 1 delivery bar
  is low. DLANE stops all of them (0 graduate both rungs). DSLOW is the
  warm-up rung; DLANE is the one that gates.

**Calibration vs held-out.**

| | calibration (seeds 0-7 / 24-39) | held-out (700-739) |
|---|---|---|
| W5 certified | 8/8/8, 16/16/14 | 39/40, 40/40, 37/39 |
| W5 KEEP / fresh W1 | 54/72, 110/138 (80%) / 14/24, 29/46 (63%) | 262/348 (75%) / 76/116 (66%) |
| W6 certified | 4/5/4 of 8, 6/13/0 of 16 | 22/40, 26/40, 6/39 |
| W6 KEEP / fresh W1 (seeds 24-39) | 51/57 (89%) / 16/19 (84%) | 110/162 (68%) / 34/54 (63%) |

The §23.4 prediction (W5 passes K1 and fails K2 with W1 kept ~65-80%; W6
fails K1 at ~40-50%) held: W5 K1 passed, W1 kept 66-75%; W6 certified 45%
pooled (54/119).

### 24.3 K5 — chain confirmation (CampaignPathSim, PS_WORLDS = 49)
One held-out seed per line (700), W1 -> W5 and W1 -> W6 on the deployed
contracts (PS_LINE 0 / 1 / 2, PS_SEED0 700, PS_WORLDS 49), diffed against the
twin (`w56/cross56.js`) with the gas column stripped:

| line | log lines | result | W5 | W6 |
|---|---|---|---|---|
| ladder | 414 | **identical** | certified, 1 life, 256 races, KEEP 3/3 | not certified (every life used, 4,928 races) |
| ring | 380 | **identical** | certified, 6 lives, 1,600 races, KEEP 3/3 | not certified (every life used, 2,704 races) |
| balanced | 309 | **identical** | certified, 2 lives, 848 races, KEEP 3/3 | certified, 4 lives, 2,528 races, KEEP 0/3 |

Max gas per call (all three lines): W5 probe **25.64M**, retain 13.3M,
pooled Trial 19.7M; W6 probe 14.4M, retain 12.2M, pooled Trial 19.3M (W1:
probe 22.1M, Trial 20.4M). **9 of 169 W5 probes exceed 24M** (24.2-25.6M):
every one is a graduating DLANE probe (6 current + 8 review races, all run
to the 44-tick budget). Under a 30M block, so declared, not failed (§23.3).
The twin script prints a world's DONE line before its KEEP lines and the
sim prints them after; the diff normalizes that print order.

### 24.4 Deviations (declared)
1. **Calibration population.** The design search used CampaignPathSim seeds
   0-23 of the W1b population (`w26/pop/calib.json`) and checked the pick on
   seeds 24-39, as pre-registered; most W6 geometry variants were screened on
   seeds 0-3 only (12 buds) and are reported as screens.
2. **W5 K3.** One single-rung driller certified (3.6% of attempts). Not
   re-tuned on held-out seeds (pre-registered rule).
3. **W6 one-rung curriculum.** W6 has a single rung, so the only memorizer
   arm drills the curriculum itself (as in §19).
4. **The engine rule changes rules v1 in place.** Nothing is deployed, so no
   rules version bump; DemoParity re-pinned nothing (still byte-exact).
5. **This lane did not include the verb-learning lane's learner fix**
   (BrainLearner / QBrainLib). Numbers will move after the merge and should
   be re-measured on the merged learner.
6. **W5 pick (declared 2026-10-04, review of lane w5w6-flow).** The §23.2
   rule selects DSLOW, DLANE, DTRIAL (min 6 is within 2 buds of 8; KEEP
   53/60 = 88% beats 54/72 = 75%); this section shipped and measured
   DSLOW, DLANE. No reason was recorded: the rule was misapplied. Corrected
   in §25 (the rule's pick ships, measured on the same held-out seeds).

### 24.5 Owner flags (lane w5w6-flow)
1. **W6 fails K1 on held-out: 55 / 65 / 15% per line** (balanced 6/39).
   Without retention the old field certified 100% but kept W1 in 2%; with
   the flow rebuild and retention armed, certification and W1 health trade
   off. Every W6 geometry, mode and engine variant screened is at or below
   the pick (§23.4).
2. **W1 retention short of 90% on both worlds (K2 fails).** W5 keeps W1 in
   60-84% of KEEP calls (fresh W1 43-83%); W6 33-87% (fresh 17-85%). Up
   from 18% / 2% before this lane. Balanced is the weakest line on both.
3. **W5 K3: one generalist driller certifies (3.6% of attempts).**
4. **HARVEST WORK DONE is a rules v1 engine change** (in place; nothing
   deployed). Mirrored in demo/engine.js; DemoParity byte-exact.
5. **W5 / W6 lineage sources are W1 only** (`setSources(W1)`), retention
   1 in 8, retain 8 W1 draws.
6. **W5 / W6 daily ghosts must be re-picked.** The daily families 5 / 6
   now draw the flow Trial families (44 ticks); `script/data/daily-ghosts.json`
   W5 / W6 ghosts were picked on the old ladder / field families.
   **Closed 2026-10-04** (research/dailies-difficulty.md §7, lane
   ghosts-dailies): all six ghosts re-picked; W5's daily became the
   two-delivery DMIX2 family (64 ticks), W6's daily needs 2 harvests.
7. **Interaction with the verb-learning lane's learner fix**: re-measure
   after merge. **Closed 2026-10-04 (§24.6): no change, log-identical on
   chain.**
8. **Negative results documented** (§23.4): W6 west / north / south /
   goo-backed / loop pockets, on-route plots, EVENT_COUNT PARK, anchor mask,
   W1-mode rehearsal, the W1 refresher.
9. **A graduating W5 DLANE probe costs up to 25.6M gas** (9 of 169 W5
   probes over 24M on chain; under a 30M block). Fewer W5 review races is
   the obvious lever; not measured. **Closed 2026-10-04 (§25.6): <= 21.4M
   on chain, review races unchanged.**

### 24.6 Integration with the verb-learning and audit-fixes lanes (2026-10-04)

The three 2026-10-03 lanes were merged into claude/nice-fermat-qh18kf in the
order verb-learning, w5w6-flow, audit-fixes. Both of the first two lanes had
written a "§22"; the verb-learning lane keeps §22 and this lane's sections are
renumbered §23 (pre-registration) and §24 (results). Only the numbers
changed, and every reference this lane made to its own sections was
renumbered with them. The lane's commit messages still say s22 / s23.

**Flag 7 (re-measure after the learner fix): closed, no change.** The
learner change (§22.11) acts only on kind-3 cars under a nonzero
`nnTrainMask`, which only `setBrainSpec` sets (W3 / W4). W5 / W6 buds branch
in from W1 buds (kind 2) and the worlds carry no brain spec, so their
training path is untouched by construction. On chain, CampaignPathSim
W1 -> W5 / W6 (PS_WORLDS 49, seed 700, all three lines) on the merged tree
reproduces this lane's §24.3 chain logs line for line: 414 / 380 / 309
PROBE / RETAIN / LIFE / KEEP / TRIAL / DONE lines, 0 different once the gas
column is set aside. Gas moved by at most 4 per call (the merged bytecode
layout); the W5 probe maximum is still 25,639,079.

Integration fixes that touch this lane's content:
- test/StackHarness.sol (audit-fixes) and test/WagerHouseEdgeSim.t.sol
  (wager-economics) still passed the old `buildFarm` third argument (the bar,
  10) where the W1 world id now goes. They now pass `r.world1Id`.
- test/fixtures/wager-parity.json: the W5 / W6 daily-wager rows were
  regenerated on the flow daily families (DailySpecs 44 / 44 ticks, W6 mode
  ripen 1, harvest 60). The W1-W4 rows come out identical. The W5 / W6
  bettor brains and ghosts are still pre-flow populations (flag 6), and so
  are the W5 / W6 rates in script/data/wager-rates.json, which
  research/wager-house-edge.md measured on the old families.
- FamilyTracks: DELIVERY / FARM also take the flow kinds DSLOW / DLANE /
  DTRIAL and FFIELD / FTRIAL, so a community world can use the W5 / W6
  lessons tile for tile. Kind 0 (the daily family) now draws DTRIAL /
  FTRIAL through WorldFamilyGen.

## 25. W5 pick-rule correction (lane w5w6-flow-v2, 2026-10-04) — PRE-REGISTRATION

Written and committed BEFORE any run of the corrected pick on calibration
seeds 24-39, on held-out seeds 700-739, or on chain.

### 25.1 The finding (review of lane w5w6-flow)
The §23.2 pick rule (committed in 88cc843a before any calibration run) is:
the highest min-over-lines certification; within 2 buds of it, the higher
KEEP pass rate; then the fewer median training races. Applied to the §23.4
W5 table:
- highest min-over-lines: DSLOW, DLANE (8 / 8 / 8, min 8);
- within 2 buds of 8 (min >= 6): DSLOW, DLANE (KEEP 54/72 = 75%) and
  DSLOW, DLANE, DTRIAL (7 / 7 / 6, min 6, KEEP 53/60 = 88%); every other
  candidate has min <= 5;
- the higher KEEP pass rate: **DSLOW, DLANE, DTRIAL**.

Raw: scratch `w56/r/g8_w5lane.txt` and `w56/r/g9_w5a.txt`. The lane shipped
DSLOW, DLANE and recorded no reason; §24.4 did not declare it. It was a
misapplication of the pre-registered rule (an undeclared deviation). The W6
pick does follow the rule (harvest 60: KEEP 36/39, beats harvest 100 at
28/42 and FFIELD + FTRIAL at 14/27).

### 25.2 Remedy (decided now)
The rule decides. **W5 ships the rule's pick: rungs DSLOW, DLANE, DTRIAL**
(FlowTracks lessons, seed 0 each; the DTRIAL lesson is the third rung, its
8-draw probe pool is DTRIAL seeds from 100 and the 16-draw pooled Trial is
DTRIAL seeds from 1000, every pool tile-distinct from all three rungs).
Everything else is unchanged from §24.1 (>= 1 delivery per probe race and per
pooled Trial race, 6 of 8, 44 ticks, sources W1, rehearsal 1 in 8, retain 8).
This ship decision is fixed before any held-out number of the rule's pick
exists; it does NOT depend on how the held-out numbers compare with §24.2's.
If the owner prefers DSLOW, DLANE after seeing both, that is an owner
override and is recorded as a deviation from §23.2.

### 25.3 Runs and pass/fail (the §23.3 numbers, unchanged)
1. **Reproduction** (calibration seeds 0-7): re-run `g8_w5lane` and `g9_w5a`
   with this worktree's engine; the twin is deterministic, so both summary
   lines must match §23.4 exactly. A mismatch is reported and the §23.4 table
   corrected.
2. **Calibration check** of the rule's pick on seeds 24-39 (16 per line), as
   §23.2 prescribes for the pick. Reported.
3. **Held-out** PathSim seeds 700-739 per line (the §23.3 population). The
   same seeds were used for the §24 config; the rule's pick was fixed from
   calibration data only, so they still confirm it independently. Judged:
   K1 >= 90% certification per line; K2 >= 90% of KEEP retain(W1) calls pass
   AND >= 90% of certified buds pass every fresh W1 family; K3 controls
   certify in <= 1% of attempts per arm pooled over lines (arms: memorizer on
   rung 1 / rung 2 / rung 3 (the DTRIAL lesson), OFF, BLANK, GEN; 8 buds per
   line per arm); K4 fresh Trial-family draws reported.
4. **K5 chain**: CampaignPathSim seed 700 per line, PS_WORLDS = 17 (W1 + W5;
   W6 is unchanged and was confirmed in §24.3), log-identical to the twin;
   gas per call < 24M, a call between 24M and 30M declared.

Prediction (from calibration only): certification lower than §24's
(calibration 20/24 vs 24/24), so K1 may fail on a line; KEEP higher
(calibration 88% vs 75%) but K2 most likely still fails (< 90%); median
training races up roughly 3-4x (calibration 3,072 vs 848).

### 25.4 Results (lane w5w6-flow-v2, 2026-10-04; raw: scratch `w56v2/r2/`)
Harness: the §24 twin (`w56v2/`, byte-exact `demo/engine.js`), unchanged
except that the W5 default config is now the rule's pick.

**1. Reproduction (calibration seeds 0-7).** Both §23.4 rows reproduce
exactly: DSLOW, DLANE `cert 24/24 [8,8,8], KEEP 54/72, fresh W1 14/24,
races 848`; DSLOW, DLANE, DTRIAL `cert 20/24 [7,7,6], KEEP 53/60, fresh W1
14/20, races 3,072` (`rep_g8_w5lane.txt`, `rep_g9_w5a.txt`). The rule's
reading in §25.1 stands.

**2. Calibration check, seeds 24-39 (16 per line).** 13 / 10 / 13 of 16
certified; KEEP 36/39, 29/30, 27/39 (92/108 = 85%); every fresh W1 family
8/13, 9/10, 7/13 (24/36 = 67%). (§23.4's DSLOW, DLANE: 16/16/14, KEEP 80%,
fresh 63%.)

**3. Held-out, seeds 700-739 per line (the rule's pick).**

| criterion | ladder | ring | balanced | verdict |
|---|---|---|---|---|
| **K1** certification >= 90% | 29/40 (72.5%) | 27/40 (67.5%) | 31/39 (79.5%) | **FAIL** |
| **K2a** KEEP retain(W1) calls passed | 64/87 (74%) | 75/81 (93%) | 66/93 (71%) | **FAIL** |
| **K2b** certified buds passing every fresh W1 family | 16/29 (55%) | 24/27 (89%) | 17/31 (55%) | **FAIL** |
| **K4** fresh Trial-family draws (median of 16) | 16 | 16 | 16 | reported |
| median training races, certified buds / all parents | 2,480 / 4,512 | 1,488 / 2,704 | 2,096 / 2,624 | |

Side by side with §24.2 (DSLOW, DLANE, same seeds), pooled over lines:

| | DSLOW, DLANE (§24) | DSLOW, DLANE, DTRIAL (rule's pick) |
|---|---|---|
| certified | 116/119 (97%) | 87/119 (73%) |
| KEEP retain(W1) | 262/348 (75%) | 205/261 (79%) |
| fresh W1, every family | 76/116 (66%) | 57/87 (66%) |
| median training races, certified | 864 / 304 / 848 | 2,480 / 1,488 / 2,096 |

The §25.3 prediction held for direction: certification dropped and K1 now
fails on every line; KEEP rose a little (75 -> 79%) and K2 still fails;
training roughly 3-5x longer. The fraction of certified buds that keep
every W1 family did not change (66%).

**K3 controls through the gate** (8 buds per line per arm, pooled, 960
attempts per arm):

| arm | graduated all 3 rungs | retained | certified attempts | lock OFF (reported) |
|---|---|---|---|---|
| memorizer, rung 1 (DSLOW) | 1 | 1 | **35 (3.6%) FAIL** | 53 |
| memorizer, rung 2 (DLANE) | 0 | 0 | 0 | 35 |
| memorizer, rung 3 (DTRIAL lesson) | 2 | 1 | **40 (4.2%) FAIL** | 118 |
| OFF (W1-certified, untrained) | 0 | 0 | 0 | 167 |
| BLANK (random kind 2) | 0 | 0 | 0 | 0 |
| GEN (Genesis starter) | 0 | 0 | 0 | 0 |

- The rung-1 driller that certifies is the same bud as in §24.2 (ladder,
  seed 707): it also graduates the DTRIAL rung's fresh probes.
- A DTRIAL-lesson driller (ladder, seed 706; 2,400 races on the Trial
  family's seed-0 lesson) graduates all three rungs, keeps W1 and passes the
  pooled Trial in 40 of 40 attempts. Training on one Trial-family lesson
  transfers to the 16 pooled Trial draws (fresh seeds of the same family).
  With a rung drawn from the Trial family, the Trial tests the training
  family, not a new one. K3 fails on two arms.

**4. K5 chain (CampaignPathSim, PS_WORLDS = 17, seed 700 per line).**

| line | log lines | result | W5 |
|---|---|---|---|
| ladder | 413 | **identical** | certified, 8 lives, 5,184 races, KEEP 1/3 |
| ring | 489 | **identical** | not certified (every life used, 6,928 races) |
| balanced | 175 | **identical** | certified, 2 lives, 1,536 races, KEEP 3/3 |

(`cmp_*_700.txt`; the twin prints DONE before KEEP, the sim after, and the
diff normalizes that print order, as in §24.3.) Max gas per call: W5 probe
**29.27M**, retain 12.6M, pooled Trial 19.0M (W1 probe 22.1M, Trial 20.4M).
**31 of 853 W5 probes exceed 24M**: 18 graduating DLANE probes (max 25.86M)
and 13 graduating DTRIAL-lesson probes (max 29.27M). All under a 30M block,
so declared, not failed (§23.3), but the largest leaves 0.73M of headroom.

### 25.5 What ships, and why
W5 ships the rule's pick, DSLOW, DLANE, DTRIAL, as fixed in §25.2 before
these numbers existed. On held-out it fails K1 (67-80%), K2 (71-93% KEEP,
55-89% fresh W1) and K3 (two driller arms, 3.6% and 4.2%). The §24 config
(DSLOW, DLANE) measured better on K1 (95-100%) with the same W1 retention
(66% fresh) and failed K3 on one arm. Switching back is an owner decision
(owner flag 10); it would be recorded as a deviation from §23.2, with this
section as its measured reason.

### 25.6 Other fixes in this lane (review of w5w6-flow, non-blocking)
- **HARVEST WORK DONE is pinned in the default suite.** FarmWorld.t.sol:
  a random walk in a 1-wide corridor with one plot harvests it and finishes
  early (fin, steps < 100); the same corridor plus a walled-off plot never
  finishes (steps = 100); a two-car shared-field race marks only the car
  that harvested the last plot as done.
- **Declared: multi-car farm races.** In a co-op or PvP farm race only the
  car that harvests the last plot is done and earns the finish bonus; its
  partners run to maxTicks with nothing left to score (wasted gas,
  asymmetric bonus under team scoring). This rules v1 change applies to
  every multi-car EVENT_COUNT farm race, not just the solo W6 campaign
  (coop-farming.md).
- **WorldCampaign Trial `ok`** again requires `pool.length != 0` on both
  branches (a legacy non-pooled Trial never reads `ok`, and now cannot
  compute it true). WorldCampaign 24,167 B.
- **§24.2 label.** The "median training races (certified buds)" row was
  the median over all parents. Relabelled; the certified-only W5 medians
  are 864 / 304 / 848.

### 25.7 Owner flags (lane w5w6-flow-v2)
10. **W5 pick: rule vs measured.** The §23.2 rule's pick (shipped) fails
    K1 on held-out (72.5 / 67.5 / 79.5%) where DSLOW, DLANE passed
    (97.5 / 100 / 94.9%), with W1 kept no better (66% fresh either way).
    Switching back is an owner override of §23.2.
11. **W5 K3 fails on two arms** (DSLOW driller 3.6%, DTRIAL-lesson driller
    4.2%): a Trial-family lesson as a rung makes the pooled Trial an
    in-family test.
12. **W5 probe gas 29.27M** (31 of 853 probes over 24M on chain; the
    graduating DTRIAL-lesson probe is the largest). Under a 30M block by
    0.73M. Fewer review races, or a tick budget under 44, are the levers;
    not measured.
13. **Multi-car HARVEST WORK DONE** (§25.6): only the last harvester
    finishes; partners idle to maxTicks.
Flags 1-9 of §24.5 stand. The W5 lines of flags 2, 3 and 9 are superseded
by flags 10-12.

### 25.8 Sizes and tests (2026-10-04)
WorldCampaign 24,167 B, PocketGP 24,164, QRulesV1 24,086, BrainStore
23,510, WagerEscrow 23,876 (all under 24,576). Default suite in sparse
groups: [A-F] 116, [G-Q] 116, [R-Z] 274 tests, all pass (the [A-F] run
first failed DemoParity's 9 tests only because the untracked
test/parity/out/ directory did not exist in the fresh worktree; re-run
9/9). `node test/demo-parity.js`: all 8 scenarios byte-exact, world maze
792 candidates byte-exact. demo/campaign-data.js regenerated from a
private anvil deploy (231 tracks).

### 25.9 Integration into claude/nice-fermat-qh18kf (2026-10-04)
Merged after the verb-learning, w5w6-flow and audit-fixes lanes (§24.6).
The lane wrote this section as "s24" and referred to the W5 / W6 flow
sections as s22 / s23; on this branch those are §23 / §24, so this section
is §25 and every reference was renumbered (s22 -> §23, s23 -> §24, s24 ->
§25) in the docs and code comments it touched. One reference was repointed,
not just renumbered: the §24.2 table's relabelled row cited "§24.4" for the
label fix, which is described in §25.6, so it now cites §25.6. The lane's
commit messages still say s22 / s23 / s24.

On the merged tree (lane learner change from §22 included):
- **K5 re-check.** CampaignPathSim W1 -> W5 (PS_WORLDS 17, seed 700, every
  line) gives 413 / 489 / 175 log lines, identical to this lane's chain logs
  (`w56v2/r2/chain_*_700.log`) once the gas column is set aside. The max
  W5 probe gas is 29,266,798 (lane 29,266,799).
- Default suite 80 suites / 530 tests pass (the three new FarmWorld tests
  included); DemoParity + `node test/demo-parity.js` all 8 scenarios
  byte-exact, world maze byte-exact; WagerHouseEdgeSim 2 / 2; every
  *Sim.t.sol compiles.
- Sizes: WorldCampaign 24,167 is now the tightest runtime (409 B headroom),
  then PocketGP 24,164, WagerEscrow 24,089, QRulesV1 24,086.
- EIP-170 anvil rehearsal (DeployMainnet + RegisterWorlds + RegisterStarters
  + RegisterDailies): 414 txs, 429,546,589 gas, none failed; W5 has a third
  probe pool on chain. demo/campaign-data.js re-dumped from that chain is
  byte-identical to the lane's regeneration (231 tracks).

## 26. Per-call gas budget: every Trial / probe / retain / daily call under 24M (lane w4-trial-gas, 2026-10-04) — PRE-REGISTRATION

Written and committed before any population run of this lane (commit order is
the audit trail). Base: the 2026-10-04 integration (bcbb737a).

**Problem.** §17 / §21 flag 3: the W4 Trial costs 25.4M gas on chain (up to
28.2M, §22.11 H6). §24.5 flag 9: a graduating W5 DLANE probe costs up to
25.6M. Verb-world probes reach 23.5-24.6M (§14, §22.11). The budget is
**24,000,000 gas per player transaction** (80% of a 30M block).

**Calls in scope.** WorldCampaign `probe`, `retain`, `trial`; WorldLoops
`rollDaily`, `claimDaily`, `commitDailyWager`, `settleDailyWager`,
`challengeWorldGhost`, `settleWorldGhost`. Reported but out of scope:
`train(n)` (per training race) and budding.

### 26.1 Exploration so far (declared; engine-direct races, no population)
`test/TrialGasSim.t.sol` (sims) races a Genesis founder (kind 2) and the same
brain promoted to kind 3 on each world's first Trial-pool draw at tick
budgets 1-40:
- A kind-3 eval race costs about **125-130k gas per tick** (110-160k by
  content and nerves) plus ~0.4-0.5M per race. A kind-2 eval race costs
  about 28-45k per tick.
- `test/ForwardGasSim.t.sol` (sims): `QBrainLib.forwardMLP9`, the kind-3
  forward pass, is a plain-Solidity "reference kernel" (its own comment
  defers the assembly pass). It costs **84k gas per call**, about 2/3 of a
  kind-3 tick. The kind-2 assembly kernel costs 23k.
- An unrolled assembly kernel shared by kinds 2 / 3 / 4 computes
  bit-identical q columns and hidden units for **13k** (kind 3) and **10k**
  (kind 2). It is checked on random models and observations against the old
  kernels kept verbatim in `test/ForwardKernel.t.sol`.
- Training races are far larger (reported, out of scope): kind-2 W1 training
  race 14M at 74 ticks; kind-3 W3 training race 28.8M at 100 ticks.

### 26.2 Levers (smallest behavioral change first)
- **L1 (behavior-identical).** The shared assembly MLP kernel for kinds
  2 / 3 / 4. No race, weight, event or log changes except gas.
- **L2 (verdict-preserving).** Adopted only if, after L1, a call fails P1 or
  P2 on the CALIBRATION census. Bar-capped eval races in `probe` and the
  pooled `trial` on racing worlds: a race stops at min(its bar, the world's
  tick budget), as `retain` already does. Every race's pass/fail is the same,
  so graduation and certification are the same. Only the payload of races
  over their bar changes (steps 0, the Trial's meanX10).
- **L3 (behavior-changing).** Adopted only if L1 + L2 still leave a call over
  budget on calibration, and only for that call type. It is the smallest of:
  fewer review races, a two-call (commit / continue) Trial or probe, a
  shorter tick budget, smaller draws. An L3 lever needs criterion N2.
- Any lever touching WorldCampaign goes into a library (WorldCampaign has
  451 B of EIP-170 headroom).

### 26.3 Measurement protocol
- **G1, chain census.** `test/CampaignPathSim.t.sol` (PS_WORLDS 63: W1, then
  W2-W6 branched from the W1 bud; every probe / retain / Trial gas logged)
  and `test/CallGasSim.t.sol` (the real stack via StackHarness; the shipped
  certified daily-ghost brains loaded into the player's own buds; every rung
  probed, retain(W1), Trial; rollDaily / claimDaily / both wagers over 10
  days; train(1) / train(15) reported).
- **G2, twin tick census.** Scratch `tg/cross.js` is the CampaignPathSim twin on
  the byte-exact JS engine (`demo/engine.js`, untouched by L1). It prints the
  chain's PROBE / RETAIN / LIFE / TRIAL / KEEP / DONE lines plus the ticks of
  every race of every call. On every chain-run path, its lines must equal
  the chain's (gas set aside). Per (world, call type), a gas model
  `gas = a + b x total ticks` is fitted on the chain calibration logs. Its
  largest residual is added as a margin. It then ranks every call of the
  twin populations, and the predicted worst calls are re-run on chain.
- **G3, protocol bound.** Per world and call type: every race at its cap
  (passing races at their bar, the deciding race at the tick budget) times
  the measured worst per-tick gas. Reported, not judged.

**Populations.**
- CALIBRATION: chain PathSim seeds 0-1 per line; twin seeds 0-39 per line (cross.js regenerates each W1 path; the arms start from
  the W1b population `w26/pop/calib.json`).
- HELD-OUT: twin seeds 500-539 per line (`w26/pop/k.json`, W1-certified
  39 / 40 / 37). No W3-W6 study has used them; the W2 lane used them for its
  confirmation #3. Chain: seeds 500-501 per line, plus the twin-predicted
  worst-call seeds of 500-539.

### 26.4 PASS criteria (held-out unless stated)
- **P1** Every chain-measured call on the calibration AND held-out paths is
  <= 24,000,000 gas, on every world.
- **P2** The model-predicted worst call of every (world, call type) on the
  held-out twin population, re-run on chain, is <= 24,000,000 gas.
- **P3** (reported; flagged if over 24M) the G3 bound per call type.
- **N1 (not weakened, L1 / L2).** For every chain path run before and after
  the change on the same seeds, the PROBE (passed, graduated, n), RETAIN
  (passed, recorded, n), LIFE, TRIAL (certified, meanX10), KEEP and DONE
  lines are identical. For L2, n of a failed probe and meanX10 are exempt.
  For L2, the twin must also show identical probe and Trial verdicts, capped
  vs uncapped, over the whole held-out population (curriculum and arms).
- **N2 (reported for L1 / L2; judged for L3).** On held-out seeds 500-539
  (twin), per line: W3 / W4 certification, and the control arms through the
  gate (OFF = W1-certified untrained branch-in, BLANK, GEN, single-rung
  memorizers mem0-mem2; 10 per line per arm). W5 is the same with its own
  arms. For an L3 lever: certification must be >= the unchanged protocol's
  on the same seeds minus 3 pp per line, and no arm may certify more buds
  than under the unchanged protocol.
- **Invariants.** DemoParity byte-exact (`node test/demo-parity.js`: "all 8
  scenarios byte-exact" + the world maze); every runtime < 24,576 B; the
  default suite green.

**PREDICTION.** L1 alone cuts every kind-3 call to ~45-55% of its gas (W4
Trial ~12-14M), W5 probes to ~18-20M, and W1 / W2 probes by ~10-20%. P1 and
P2 PASS with L1 only. The P3 bound stays over 24M for the kind-2 W1 / W2
probes (13 passing races at the bar, then a 100-tick DNF) and possibly for
the W5 probe. Certification and arms are unchanged by construction (N1).

### 26.5 Interim results (L1 only) and deviation D1 — written before any L1b run
Recorded after a container restart interrupted the lane; every number below
was measured before the restart, on the L1 build (shared assembly kernel,
`test/ForwardKernel.t.sol` green).

**N1 for L1 (chain).** CampaignPathSim seeds 0 and 1, all three lines, every
world, base vs L1: 1,365 / 1,365 and 1,276 / 1,276 PROBE / RETAIN / LIFE /
TRIAL / KEEP / DONE lines, **0 differences** (gas stripped). The twin
(`tg/cross.js`) reproduces the seed-1 chain lines exactly (1,276 / 1,276).

**Chain max gas per call, calibration seeds 0-1 (base -> L1).**

| world | probe | retain | Trial |
|---|---|---|---|
| W1 (kind 2) | 22.45M -> 21.45M | - | 21.53M -> 20.59M |
| W2 (kind 2) | 20.79M -> 19.24M | 12.30M -> 11.69M | 23.43M -> 22.06M |
| W3 (kind 3) | 16.50M -> 9.69M | 13.81M -> 7.83M | 22.81M -> 13.17M |
| W4 (kind 3) | 21.46M -> 14.36M | 13.90M -> 7.80M | **29.29M -> 19.29M** |
| W5 (kind 2) | 25.00M -> 23.42M | 12.84M -> 12.17M | 19.70M -> 18.60M |
| W6 (kind 2) | 13.30M -> 12.65M | 12.55M -> 11.93M | 19.60M -> 18.78M |

Base held-out seed 500 (chain): W4 Trial 26.41M, W5 probe 25.57M.

**L1 calibration census (G2).** Gas model fitted on the L1 chain logs of
seeds 0-1; twin seeds 0-39 x 3 lines (56,827 call lines). Predicted worst
call (model + max residual): **W2 Trial 25.51M** (ladder seed 35, an
uncertified Trial: 8 races, 483 ticks, the deciding races DNF at 100 ticks)
and **W5 probe 24.16M** (ring seed 6: 14 races, 294 ticks). Every other
(world, call) predicted <= 23.05M (W1 Trial). So, by §26.2, L1 alone fails
P2 on calibration: L2 would be adopted for W2 (the bar-capped twin census
`calcap` showed 0 verdict differences over the 56,827 lines, 334 Trial
meanX10 changes, 27% of eval ticks saved; W2 Trial predicted 22.28M) and,
because L2 cannot shorten an EVENT_COUNT race, W5 probes would need an L3
lever (predicted 24.16M under L2 too).

**Where a kind-2 race's gas goes (profiling, `test/FlameSim.t.sol`).** A
1-tick eval race on a 504-cell W5 draw costs 575k gas warm, against
~40-52k per tick after it. 450k of it is the race PROLOGUE (`_build`), and
only 32k of that is the track and brain reads: the tile-class scan costs
~250-320k (a bounds-checked byte loop over every cell calling three
affordance rows) and unpacking the 78 brain words into 1,236 params costs
~150k (the generic lane loop). A 14-race W5 probe pays this 14 times (~6M).

**Deviation D1: lever L1b (behavior-identical, inserted before L2).** Not in
§26.2. It is a second L1-class lever, strictly smaller in behavioral change
than L2 (no race, verdict, payload, event or log changes; gas only):
- `src/TileScan.sol`: the class scan and the crate / item overlays read 32
  tiles per word with the exact SWAR zero-byte test. Pinned bit-for-bit
  (flags, overlays incl. padding, multi-layer item overlays) against the
  old byte loops kept verbatim in `test/TileScan.t.sol` (all 256 byte
  values at several offsets, random grids of lengths 0-80 and 96-504, dirty
  padding).
- `QBrainLib.loadWords`: full int16 words unpack with 16 constant shifts;
  the tail word and kind 1 keep the generic loop. Pinned against the old
  loop for kinds 1-4 on random, all-ones, sign-boundary and sparse words.
- Measured (FlameSim): the warm 1-tick W5 race drops 575k -> 243k (-332k).

**Revised rule (D1).** L2 / L3 are decided on the CALIBRATION census of the
L1 + L1b build: the gas model is re-fitted on new L1 + L1b chain logs of
calibration seeds 0-1 (all lines, PS_WORLDS 63), and the twin calibration
census (unchanged: L1b changes no race) is re-ranked. L2 is adopted only if
a call still fails P1 or P2 there; L3 only if L1 + L1b + L2 still fail.
P1 / P2 / N1 / N2 / invariants and the held-out populations are unchanged.
N1 for L1 + L1b is judged on calibration seeds 0-1 AND held-out seeds
500-501 (chain, against the base logs).

**PREDICTION (L1 + L1b).** Every eval race saves ~0.2-0.35M (more on larger
grids and kind 3-4 brains; W5 / W6 draws are the largest grids). Predicted
calibration worst: W5 probe ~19-20M, W2 Trial ~21-22M, W1 Trial / probe
~19-20M, W4 Trial ~17-18M. P1 and P2 PASS without L2 / L3; N1 holds (0
differences); certification and arms unchanged by construction.

### 26.6 Results (L1 + L1b, 2026-10-04)

> **Superseded for W5 (2026-10-04, §26.8-§26.9).** Everything below was
> measured on base bcbb737a, where W5 had two rungs (DSLOW, DLANE). The
> integration head f609ae8a ships three (DSLOW, DLANE, DTRIAL; §25.2), and
> review found a W5 probe over 24M on this lane's code once merged (§26.8).
> So the W5 rows, the "P1 PASS" verdict and flag 5's W5 claim do not hold
> for what ships. §26.9 has the re-measurement on the merged tree.

**Verdict: P1 PASS, P2 PASS, N1 PASS; P3 over 24M for 7 call types
(reported). L2 and L3 were NOT adopted** (§26.5 rule: the L1 + L1b
calibration census has every call under budget). No race, verdict, weight,
event payload or log changed; the twin is untouched and DemoParity stays
byte-exact. The skill test is the same test. Against the §26.5 prediction:
the per-race saving was 0.2-0.35M as predicted, but the worst W5 probe is
21.4M (predicted 19-20M) and the worst W2 Trial 22.2M (predicted 21-22M);
W1 (19.8M) and W4 Trial (19.1M) are within or near their predictions.

**N1 (chain, same seeds, base vs L1 + L1b, gas stripped).** Calibration
seeds 0 / 1: 1,365 / 1,365 and 1,276 / 1,276 lines, 0 differences.
Held-out seeds 500 / 501: 1,759 / 1,759 and 1,435 / 1,435, 0 differences.
Every chain path of this section also equals the twin line for line (the 4
full seeds above plus 26 single-path worst-call runs, 3,723 lines).

**P1: chain max gas per call (L1 + L1b).** Calibration = seeds 0-1, all 3
lines, all 6 worlds (2,504 calls). Held-out = seeds 500-501 plus the 26
predicted-worst paths below (6,597 calls). Base column = base max over
calibration seeds 0-1 and held-out seed 500.

| call | base | calibration | held-out |
|---|---|---|---|
| W1 probe (kind 2) | 22.45M | 19.12M | 19.55M |
| W1 Trial | 21.56M | 18.58M | 19.78M |
| W2 probe | 20.79M | 16.94M | 17.07M |
| W2 retain | 12.30M | 10.40M | 11.31M |
| W2 Trial | 23.43M | 19.71M | **22.20M** |
| W3 probe (kind 3) | 16.50M | 8.68M | 9.08M |
| W3 retain | 13.81M | 7.29M | 7.24M |
| W3 Trial | 22.81M | 12.02M | 13.34M |
| W4 probe (kind 3) | 21.46M | 13.20M | 14.51M |
| W4 retain | 13.90M | 7.26M | 7.46M |
| **W4 Trial** | **29.29M** | **17.96M** | **19.09M** |
| W5 probe (kind 2) | 25.57M | 20.55M | 21.41M |
| W5 retain | 13.57M | 10.98M | 11.66M |
| W5 Trial | 20.43M | 16.46M | 17.89M |
| W6 probe | 13.30M | 11.67M | 13.33M |
| W6 retain | 13.58M | 10.62M | 11.68M |
| W6 Trial | 19.60M | 17.38M | 18.17M |

The W4 Trial drops 29.3M -> 19.1M at worst (-35%); kind-3 calls drop
40-50% (the forward kernel), kind-2 calls 12-20% (the prologue).

**P2: model-predicted worst calls, re-run on chain.** The gas model was
re-fitted on the L1 + L1b calibration chain logs (per world and call:
gas = a x races + b x ticks, plus the largest calibration residual). The
calibration twin census (seeds 0-39 x 3 lines, 56,827 call lines) predicts
every call under budget; the largest are W2 Trial 23.07M (an uncertified
Trial: 8 races, 483 ticks), W5 probe 21.30M, W1 Trial 20.76M. So by §26.5
neither L2 nor L3 is adopted. On the held-out twin census (seeds 500-539
x 3 lines) the worst passing AND the worst failing call of every (world,
call type) were re-run on chain (26 paths):

| call | predicted worst (held-out) | chain |
|---|---|---|
| W1 Trial (fail, balanced 514) | 21.81M | 19.59M |
| W1 probe (pass, balanced 530) | 20.19M | 19.55M |
| W2 Trial (pass, ladder 514) | 21.65M | **22.20M** |
| W2 probe (pass, ladder 505) | 17.53M | 16.98M |
| W5 probe (pass, balanced 529) | 21.43M | 21.41M |
| W4 Trial (fail, ladder 527) | 19.22M | 19.09M |
| W4 probe (pass, ladder 522) | 14.70M | 14.51M |
| W6 Trial (pass, ring 533) | 18.26M | 18.17M |
| W5 Trial (fail, ladder 509) | 18.20M | 17.87M |

Every one is under 24M. **Deviation D2 (declared):** the model
UNDER-predicted the held-out W2 Trial by 0.55M (22.20M on chain vs 21.65M):
the calibration residual did not cover it. Applying that error to the
calibration worst gives ~23.6M for the W2 Trial: under 24M, but the margin
is the thinnest of any call (flag 1).

**Daily loops and wagers (CallGasSim, real stack, the shipped certified
ghosts in the player's buds, 10 days x 6 worlds).** Max per call over the
days (base -> L1 + L1b): rollDaily <= 5.41M (unchanged: no race),
claimDaily <= 5.55M -> 3.60M, commitDailyWager <= 3.28M,
settleDailyWager <= 9.76M -> 6.09M, challengeWorldGhost <= 3.26M,
settleWorldGhost <= 14.19M -> 13.52M (W2: two cars, 100-tick trial track).
Every daily call is far under 24M. Reported only (out of scope): train(1)
W1 kind 2 18.19M -> 16.36M, W4 kind 3 10.43M -> 5.04M; train(15) W1 262M
-> 235M (players must split training into small batches: flag 3).

**P3 / G3 protocol bound (reported).** Every race at its cap (passing races
at their bar, the deciding races at the tick budget), with the fitted
model: W1 probe 34.9M, W5 probe 35.1M, W2 probe 28.1M, W1 Trial 27.8M,
W2 Trial 26.7M, W4 probe 26.7M, W4 Trial 26.5M are over 24M; every other
call type is <= 22.3M. No sampled path comes near these bounds (the
largest held-out chain call is 22.2M), because a real policy cannot sit
exactly at the bar on every draw. Bar-capped eval races (L2) would cut the
racing bounds by the DNF tail only (W1 probe 802 -> 756 ticks); it is not
adopted because P1 / P2 pass without it (flag 2).

**N2 (reported; unchanged by construction).** The twin (`demo/engine.js`)
is untouched by L1 / L1b, so these are the shipped protocol's numbers on
held-out seeds 500-539 (twin; W1-certified buds per line 39 / 40 / 37):

| world | ladder | ring | balanced |
|---|---|---|---|
| W1 (of 40 paths) | 39 | 40 | 37 |
| W2 (of W1-certified) | 39/39 | 36/40 | 36/37 |
| W3 | 39/39 | 40/40 | 33/37 |
| W4 | 34/39 | 36/40 | 30/37 |
| W5 | 37/39 | 40/40 | 34/37 |
| W6 | 15/39 | 28/40 | 9/37 |

Control arms through the gate (10 buds per line per arm, 40 Trial attempts
each): OFF-world (W1-certified, untrained branch-in), BLANK and Genesis
(GEN) arms certify **0** buds on W3, W4 and W5, except one W4 OFF bud on
the balanced line (1/30). Single-rung memorizers certify W3 2-7 / 10 and W4
3-7 / 10 per line (the known verb generalists of §22 H4), W5 0-1 / 10.
With the Trial lock forced off, the same arms pass far more Trial attempts
(e.g. W5 OFF 112 / 123 / 10 of 400 per line, W5 mem1 55 / 160 / 13; through
the gate 0 / 0 / 0 and 0 / 40 / 0): the gate is what holds them, as in
§22-§24.

**Wager economics (research/wager-house-edge.md).** This lane re-picks no
ghost and changes no race, so the measured ghost-beat rates stand. The
house-edge gate (`python3 scripts/wager-house-edge.py`, held-out) PASSES A1
on every world: certified daily beat rate W1 24.5%, W2 31.8%, W3 47.9%,
W4 32.5%, W5 28.9%, W6 44.7%. The per-bud tail (share of certified buds
whose own daily rate is > 50%) is W1 0%, W2 1.8%, W3 36.2%, W4 7.1%,
W5 4.0%, **W6 33.3%** (flag 4).

**Sizes.** QRaceRunner 20,373 B; QRulesV1 24,069 (24,086 before the
shared kernel; 507 B under); BrainStore 23,514; WorldCampaign 24,125 (untouched);
PocketGP 24,164; WagerEscrow 24,089. Every runtime < 24,576.

**Tests.** Default suite (sparse groups [A-B] / [C-D] / [E-F] / [G-Q] /
[R-Z]): 532 tests, 0 failed (incl. the new test/ForwardKernel.t.sol 2 and
test/TileScan.t.sol 3; both kill a planted mutant of the kernel / scan).
DemoParity 8 / 8 + world maze, `node test/demo-parity.js`: "all 8 scenarios
byte-exact", world maze 792 candidates byte-exact. Sims used:
CampaignPathSim (PS_WORLDS 63 and per-world masks), CallGasSim, FlameSim,
TrialGasSim, ForwardGasSim, KernelSizeSim.

### 26.7 Owner flags (lane w4-trial-gas)
1. **The W2 Trial is the tightest call**: 22.20M measured (held-out), ~23.6M
   model worst with the observed model error. Any W2 content change that
   lengthens Trial draws or the 100-tick budget must re-measure it. L2
   (bar-capped eval races; verdict-identical on the 56,827-line calibration
   twin census) is the ready lever: -27% eval ticks.
2. **The protocol bounds (G3) are over 24M** for the 14-race kind-2 probes
   (W1 / W5 ~35M, W2 28M), the W1 / W2 Trials (27-28M) and the W4 probe /
   Trial (~26.5M). They are unreachable by sampled players (max 22.2M on
   chain over 9,101 calls) but not provably so. A call that would exceed
   the block reverts without state change: only its sender pays.
3. **train(n) is not per-call bounded**: train(15) costs 235M on W1 (kind 2;
   16M per race). The UI must batch training at <= 1 race per transaction on
   kind-2 worlds and <= 4 on kind-3 worlds (5M per W4 race).
4. **W3 and W6 ghost tails** (wager economics): 36% / 33% of certified buds
   beat the W3 / W6 ghost more than half the time, although the population
   rates (47.9% / 44.7%) pass A1. A selective bettor wins there (P3 / P4 of
   the house-edge report). Re-picking those ghosts is the ghosts-dailies
   lane's call; not changed here.
5. **Closes** §21 flag 3 (W4 Trial 25.4M) and §24.5 flag 9 (W5 probes up to
   25.6M). *Withdrawn for W5 (§26.8): measured on the 2-rung W5
   only; §26.9 has the shipped 3-rung W5.*

### 26.8 Re-measurement on the shipped 3-rung W5 (lane w4-trial-gas-v2, 2026-10-04) — PRE-REGISTRATION

Written and committed before any run of this subsection (the merge commit
cb2b5b66 precedes it; no gas, twin census or arm run was made on the merged
tree before this commit, apart from one twin reproduction of the already
published seed-700 ladder path, which matched main's chain log line for line).

**The finding (review of lane w4-trial-gas).** This lane branched from
bcbb737a, where W5 had two rungs. The integration head f609ae8a ships three
(DSLOW, DLANE, DTRIAL; §25.2), and its own §25.7 flag 12 records a
graduating DTRIAL-lesson probe at 29.27M with 31 of 853 W5 probes over 24M.
§26 never measured that rung. The reviewer put this lane's QBrainLib.sol,
QRaceRunner.sol and TileScan.sol on f609ae8a and re-ran CampaignPathSim,
seed 700, PS_WORLDS 17: the ladder line's W5 probe (life 4, rung 2, the
DTRIAL lesson) costs **24,142,329 gas, over 24,000,000: P1 FAILS** for what
ships. Ring max 23.65M, balanced 23.61M; 8 W5 probes over 23M. N1 held
(413 / 489 / 175 lines identical to main's once gas is stripped). So the
§26.6 claim "every Trial / probe / retain / daily call under 24M" was false
for the shipped W5. This lane is now merged with f609ae8a (§26.6 marked
superseded for W5), and the study is re-run on the merged tree.

**What did not change.** The merge brings only W5 content (a third rung and
probe pool) and WorldCampaign's pooled-Trial `ok` check. W1-W4 and W6
content, gates and the twin engine (`demo/engine.js`, untouched by L1 / L1b)
are the same, so their §26.6 twin census stands; the chain re-run below
re-checks their P1 on the merged build.

**Runs (in this order).**
1. **Chain census, merged L1 + L1b build, unchanged protocol** (G1):
   CampaignPathSim PS_WORLDS 63, every line, calibration seeds 0, 1 and
   held-out seeds 500, 501; plus seed 700 PS_WORLDS 17 (the review's path).
   N1: every chain path must equal the twin (`tg2/cross.js`, the §26.3
   twin pointed at the merged engine with the 3-rung W5), gas set aside.
2. **Twin census of W5** (G2): `cross.js` mask 17 (W1 then W5), calibration
   seeds 0-39 and held-out seeds 500-539, every line. Gas model per
   (world, call): `gas = a + b x races + c x ticks` least squares on the
   calibration chain logs of run 1 (seeds 0-1), plus the largest calibration
   residual. Prediction = model + residual.
3. **Decision (fixed now).**
   - If every calibration chain call (run 1, seeds 0-1) is <= 24M and every
     (world, call) of the calibration twin census is predicted <= 24M: no
     lever; go to the held-out judgment with the unchanged protocol.
   - Otherwise, for each failing W5 call type: **L2 does not apply** (W5 is
     EVENT_COUNT; there is no tick bar to cap at). **L3**, the smallest
     behavior change of the §26.2 list, is **fewer W5 review races**: a
     config value in `WorldBuilder` (W5's gate only), no contract code. It
     changes only what a probe evaluates (not training, retain, the Trial,
     the tick budget or the content). The other L3 levers are larger: a
     two-call probe needs new WorldCampaign state (409 B of EIP-170
     headroom); a shorter tick budget changes every W5 training race and
     the Trial; smaller draws change the content.
   - **Pick R\*** = the largest reviewRaces R in {7, 6, 5, 4} (probeRaces
     stays 6) for which the calibration twin census re-run with the W5
     gate (6, R) has every W5 probe predicted <= **23,000,000** (a 1M
     margin: twice the 0.55M model error of D2). Calibration seeds only.
     If no R in the set qualifies, no lever is adopted and the failure is
     reported.
   - If any non-W5 call fails, it is reported and handled by the §26.2 rule
     for that call (not expected: W1-W4 / W6 are unchanged).
4. **Held-out judgment** (the protocol that would ship: unchanged, or W5
   gate (6, R\*)).
   - **P1**: every chain call of held-out seeds 500, 501 (PS_WORLDS 63),
     seed 700 (PS_WORLDS 17) and the paths of P2 is <= 24,000,000.
   - **P2**: per line, the held-out twin census's model-predicted worst W5
     probe, W5 retain and W5 Trial, re-run on chain (PS_WORLDS 17), each
     <= 24,000,000.
   - **N1**: every chain path of this subsection equals its twin line for
     line, gas set aside.
   - **N2 (judged only if R\* is adopted)**, held-out twin seeds 500-539
     per line (`pilot.js`, the §25 harness; and `arms.js`, 10 W1-certified
     buds per line per arm), both protocols on the same seeds: W5
     certification per line under (6, R\*) >= under (6, 8) minus 3 pp; and
     for every arm (OFF, BLANK, GEN, single-rung memorizers mem0 / mem1 /
     mem2) the number of buds that pass the gated Trial at least once,
     pooled over the three lines, under (6, R\*) <= under (6, 8). If N2
     fails, R\* is NOT adopted: W5 ships the unchanged gate, its P1
     failure is declared as an owner flag, and no other R is tried on
     held-out data.
   - **Reported**: K1 / K2 / K3 of §25.3 on seeds 700-739 under (6, R\*)
     next to §25.4's; P3 (G3 bound) for W5 probes under the shipped gate;
     the per-call table rebuilt for the runbook.
   - **Invariants**: DemoParity byte-exact (8 scenarios + world maze), every
     runtime < 24,576 B, the default suite green.

**PREDICTION.** Run 1 reproduces the review: the 3-rung W5 probe max is
~24.1M on ladder seed 700, so P1 fails under the unchanged protocol, and the
calibration census predicts W5 probes over 24M. No other call changes
(W1-W4 / W6 maxima within 0.1M of §26.6). R\* = 7 (13 races, ~22.5M worst)
or 6. N2 passes: one fewer review race changes few graduations, and the
gated Trial (unchanged) keeps the arms out as in §25.4, but the
memorizer arms (already 3.6% / 4.2% in §25.4) are the likeliest to fail
"no more buds".

**Addendum (calibration result and the pick; written before any held-out
N2, P1 or P2 result was read).** Run 1 on calibration seeds 0-1 (merged
L1 + L1b, unchanged protocol): chain = twin line for line (1,506 / 1,506
and 1,764 / 1,764 lines); seed 700 (PS_WORLDS 17) 1,077 / 1,077, and the
ladder W5 probe costs 24,142,329 exactly as the review found. Calibration
chain maxima: W5 probe **24,640,074** (ring seed 0, life 4, rung 2, a
FAILED 14-race probe); every non-W5 call equals its §26.6 calibration
value (W2 Trial 19.71M, W1 probe 19.13M, W4 Trial 17.96M). So the unchanged
protocol fails P1 on calibration. Model (seeds 0-1, `a + b x races + c x
ticks`; for the Trials and the 3-race retains, where races is constant,
`a + c x ticks`): W5 probe -335,124 + 377,890 x races + 55,470 x ticks,
max residual 313,288. Calibration twin census (seeds 0-39 x 3 lines, 26,286
W5 probes): predicted worst **25.46M**; 96 probes predicted over 24M.
W5 retain <= 12.03M, W5 Trial <= 18.05M.

The pick, by the §26.8 rule (the calibration twin census re-run per gate):

| W5 gate (probe, review) | worst predicted W5 probe | predicted > 23M |
|---|---|---|
| (6, 8) shipped | 25.46M | 316 |
| (6, 7) | 23.71M | 22 |
| (6, 6) | 23.71M (a failing 12-race probe, 346 ticks) | 1 |
| **(6, 5)** | **21.61M** | 0 |
| (6, 4) | 19.95M | 0 |

**R\* = 5**: a W5 probe runs 6 rung races + 5 review races. Implemented as
`WorldBuilder.W5_REVIEW_RACES = 5` (W5's gate only); the twin runs it as
`W5GATE=6,5`. Held-out N2 / P1 / P2 / N1 follow, as pre-registered.
Declared: (i) the held-out twin census at (6, 8) was run alongside the
calibration candidates; it plays no part in the pick. (ii) Held-out chain
runs under (6, 5) use PS_WORLDS 17 (W1 + W5): CampaignPathSim branches
W2-W6 independently from the W1 bud, so the W1-W4 / W6 lines and gas are
those of the (6, 8) runs of the same seed.


### 26.9 Results on the shipped 3-rung W5 (lane w4-trial-gas-v2, 2026-10-04)

**Verdict.** With the unchanged protocol, this lane's code FAILS P1 on the
shipped W5: 5 of 3,325 W5 probes on chain are over 24M (max **24,640,074**,
calibration ring seed 0; held-out 24.03M), and the twin census predicts up
to 25.85M. The pre-registered L3 lever, **5 W5 review races instead of 8**
(R\* = 5, picked on calibration, §26.8 addendum), then PASSES P1, P2, N1 and
N2 on held-out. The W5 probe falls to **21.03M** at most on chain (0 of
3,840 over 23M). W1-W4 and W6 are unchanged by the merge and by the lever.
So the §26.6 headline holds again for what would ship *with this lane*:
every chain-measured Trial / probe / retain / daily call is under 24M. The
lever is a W5 protocol change (a W5 probe checks fewer graduated-rung
draws), so it is owner flag 6 below.

Raw: scratch `tg2/` (twin harness = §26.3's `tg/` pointed at the merged
engine, W5 = DSLOW, DLANE, DTRIAL), chain logs `tg2/gas/`.

**Unchanged protocol on the merged tree, gas set aside (N1).** Chain = twin
line for line on every path: calibration seeds 0 / 1 (1,506 / 1,764 lines,
PS_WORLDS 63), held-out 500 / 501 (1,887 / 1,915), seed 700 (1,077,
PS_WORLDS 17; the ladder W5 probe is 24,142,329, the review's number). Max
per call (calibration seeds 0-1 / held-out 500-501): W1 probe 19.13 / 19.13M,
W1 Trial 18.58 / 18.78M, W2 Trial 19.71 / 19.94M, W4 Trial 17.96 / 17.08M,
W6 Trial 17.38 / 17.16M; every non-W5 calibration maximum equals §26.6's.
**W5 probe 24.64 / 24.03M (FAIL)**, W5 retain 11.37 / 10.91M, W5 Trial
16.11 / 18.17M. Probes over 24M per seed: 0: 24.64M, 1: 24.07M, 500:
24.03M, 700: 24.14M (5 of 3,325 in all). Twin census (seeds 0-39 and 500-539
x 3 lines): predicted W5 probe worst 25.46M (calibration) and 25.85M
(held-out), 96 and 94 probes predicted over 24M.

**With the lever, W5 gate (6, 5), held-out chain** (seeds 500, 501, 700
every line, PS_WORLDS 17, plus the 8 per-line worst paths of P2; 4,774
calls; every path = twin line for line, 4,920 lines):

| call | (6, 8) held-out max | (6, 5) held-out max | (6, 5) twin-predicted worst |
|---|---|---|---|
| W5 probe | 24.03M (500-501), 24.14M (700) | **21.03M** | 21.55M |
| W5 retain | 10.91M | 11.68M | 12.03M |
| W5 Trial | 18.17M | 18.90M | 18.99M |

**P1 PASS** (every chain call <= 21.03M for W5; W1-W4 / W6 as above).

**P2 PASS.** Per line, the held-out twin census's predicted worst (6, 5)
call, re-run on chain:

| line | W5 probe (pred -> chain) | W5 retain | W5 Trial |
|---|---|---|---|
| ladder | 509: 21.55 -> 21.03M | 522: 11.60 -> 11.34M | 526: 18.99 -> 18.90M |
| ring | 511: 21.16 -> 20.62M | 506: 12.03 -> 11.68M | 523: 17.96 -> **18.14M** |
| balanced | 523: 21.50 -> 20.92M | 511: 12.03 -> 11.64M | 500: 18.82 -> 18.17M |

Deviation D3 (declared): the ring W5 Trial was under-predicted by 0.18M
(the Trial model is fitted on 6 calibration Trials); every call is still
>= 5M under budget.

**N2 PASS** (held-out twin seeds 500-539, `pilot.js` / `arms.js`, both gates
on the same seeds):

| | ladder | ring | balanced |
|---|---|---|---|
| W5 certified, (6, 8) | 24/39 | 26/40 | 30/37 |
| W5 certified, (6, 5) | **25/39** | **28/40** | **30/37** |
| KEEP retain(W1), (6, 8) -> (6, 5) | 53/72 -> 56/75 | 63/78 -> 67/84 | 56/90 -> 59/90 |
| median training races, (6, 8) -> (6, 5) | 3,328 -> 2,848 | 3,264 -> 3,200 | 3,136 -> 2,992 |

Arms (10 W1-certified buds per line per arm, 40 gated Trial attempts):
buds that pass the gated Trial at least once, pooled over lines, (6, 8) ->
(6, 5): OFF 0 -> 0, BLANK 0 -> 0, GEN 0 -> 0, mem0 1 -> 1, mem1 1 -> 1,
mem2 0 -> 0 (each the same bud, 40/40 attempts, under both gates). The
arm outputs (per bud: graduations, retains, lock-off passes, gated passes)
are byte-identical between the two gates. So fewer review races let no
extra arm bud through. The mem0 and mem1 buds that certify are single-rung
drillers like those of §25.4 K3 (flag 11 there), on the 500-series seeds.

**Reported: §25.3 K1-K3 on seeds 700-739 under (6, 5)** (the §25.4 numbers
in brackets; the harness reproduces §25.4's ladder row exactly at (6, 8)):
certified 29/40 (29), 27/40 (27), 32/39 (31); KEEP 64/87 (64/87), 75/81
(75/81), 69/96 (66/93); every fresh W1 family 16/29, 24/27, 17/32. K3
arms (8 per line): certified attempts DSLOW driller 35 (35), DLANE driller
0 (0), DTRIAL-lesson driller 40 (40), OFF / BLANK / GEN 0. So K1 / K2 / K3
still fail as in §25.4; the lever neither fixes nor worsens them.

**P3 / G3 bound (reported).** W5 probe with every race at the 44-tick budget:
(6, 8) 14 races 39.4M, (6, 5) 11 races **31.0M** (model + residual). Still
over 24M and over a 30M block; no sampled call comes near it (max 21.0M:
most probe races end before the 44-tick budget, mean 33.6 ticks). Flag 7.

**Invariants.** No contract code changed in this subsection (only
`WorldBuilder` W5's gate, `RegisterWorlds.t.sol`'s pin and
`demo/campaign-data.js`'s W5 gate). The twin engine is untouched;
DemoParity, sizes and the default suite were re-run on the merged tree
(§26.10).

### 26.10 Sizes and tests (merged tree, 2026-10-04)
Default suite on the merged tree (f4693bf0 + these docs; sparse groups
[A-B] 31, [C-D] 65, [E-F] 33, [G-Q] 114, R 49, S 28, T 40, W[a-n] 51,
Wo 121, [U-V, X-Z] 3): **535 tests, 0 failed** (the [R-Z] group was split
after repeated compile OOMs; same files). DemoParity 9 / 9; `node
test/demo-parity.js`: "all 8 scenarios byte-exact", world maze 792
candidates byte-exact (788 placed). Runtime sizes (bytes): QRulesV1 24,069,
WorldCampaign 24,167, PocketGP 24,164, WagerEscrow 24,089, BrainStore
23,514, CommunityCampaign 22,223, CommunityLoops 22,206, WorldFamilyGen
21,417, QRaceRunner 20,373; every runtime < 24,576.

### 26.11 Owner flags (lane w4-trial-gas-v2)
6. **W5 probes now review 5 graduated-rung draws, not 8** (gas lever L3).
   Held-out: certification and every control arm the same or better. It is
   still a protocol change: a W5 probe checks earlier rungs on fewer draws.
   The alternative is a code lever: a two-call probe, or ending an
   EVENT_COUNT eval race once its event minimum is met (W5 draws carry one
   item, so the verdict could not change). Neither was built here.
7. **The W5 probe protocol bound is 31.0M** (11 races x 44 ticks), over a 30M
   block. Sampled calls reach 21.0M. A call over the block limit reverts
   and only its sender pays.
8. **The tightest calls are now the W2 Trial** (22.20M held-out, ~23.6M
   model worst, §26.6 flag 1) **and the W5 probe** (21.03M held-out, 21.55M
   predicted). Re-measure W5 after any change to its rungs, pools or tick
   budget. Main's §25.4 measured this config's ancestor at 29.27M because the
   W5 rung list changed after this lane's first measurement.
9. **Closes** main's §25.7 flag 12 (W5 probe 29.27M) on this lane's code
   with the lever. §26.7 flags 1-4 stand; flag 5's W5 claim is replaced by
   this section.

### 26.12 Integration into claude/nice-fermat-qh18kf (2026-10-04)
Merged with merge commits after lane/ghosts-dailies-r (aac239e3; clean
merge). Conflicts with this lane: `research/DEV-NOTES.md` (both lanes'
entries kept; this lane's flag on the W3 / W6 ghost tails marked superseded
by the re-pick) and `demo/campaign-data.js` (generated: the ghosts lane's
file plus this lane's W5 gate `[6,5,...]`, then re-dumped from the rehearsal
chain below; content identical, only the header comment changed).

On the merged tree:
- Default suite (sparse groups): 83 suites / **543 tests, 0 failed**.
  DemoParity 9 / 9; `node test/demo-parity.js`: "all 8 scenarios
  byte-exact", world maze 792 candidates byte-exact (788 placed).
- Every `*Sim.t.sol` (53) compiles under `FOUNDRY_PROFILE=sims` (`forge
  build` per group); WagerHouseEdgeSim 2 / 2.
- Sizes: all 51 contracts / libraries in src/ under 24,576; tightest
  WorldCampaign 24,167, PocketGP 24,164, WagerEscrow 24,089, QRulesV1 24,069.
- House-edge gate (`python3 scripts/wager-house-edge.py`, held-out) exits 0:
  A1 PASS on every world, certified daily p W1 29.2%, W2 26.6%, W3 41.9%,
  W4 33.3%, W5 27.3%, W6 30.1%; per-bud tail > 50% W1 1.7%, W3 0.9%, else 0%.
  Those W5 rates were measured on a W5 population raised under the (6, 8)
  gate. Re-raised under the shipped (6, 5) gate (the ghosts lane's `gd2`
  harness with `W5GATE=6,5`; held-out seeds 700-739 certify 29 / 27 / 32,
  matching §26.9's K1 row) and re-measured against the same W5 ghost: CERT p
  27.1% [25.2, 28.9], tail 0%, A1 PASS (and H1 / H2 of
  dailies-difficulty §7.12). The committed rates file was left as measured
  (the difference is within the CI; scratch `gd3/r/wr5_held.json`).
- EIP-170 anvil rehearsal (DeployMainnet + RegisterWorlds + RegisterStarters
  + RegisterDailies, then RegisterGhosts): 420 + 19 txs, 430,679,728 +
  8,113,049 gas, none failed; manifest under cache/, ui/deployment.json
  untouched.
