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
   24M budget, under a 30M block.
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

## 22. W5 / W6 rebuilt on the flow convention, lineage retention armed (lane w5w6-flow, 2026-10-03) — PRE-REGISTRATION

Written before any calibration-grid or held-out run of this lane (commit order
is the audit trail). Owner ruling: build on each world; pets must keep W1.
Harness: scratch `w56/` = the W2-W6 harness `w26/lib.js` (line-identical to
`cw/lab.py` and to CampaignPathSim) + a pooled EVENT_COUNT Trial + the W5/W6
flow generators (`fgen.js`) + the candidate engine rules below, pointed at this
worktree's `demo/engine.js`.

### 22.1 What the prototyping found (exploration, declared; calibration seeds 0-2 only)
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

### 22.2 Design search (CALIBRATION population only)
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

### 22.3 Held-out confirmation (written now; the numbers do not move)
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

### 22.4 Addendum (written after the calibration search, BEFORE any held-out run)
Calibration search done (seeds 0-7 per line unless noted; all with W1 lineage
retention ARMED: rehearsal 1 in 8, retain 8 W1 draws; pick rule s22.2):

| W5 candidate (rungs; Trial DTRIAL, >= 1 delivery, 6 of 8, 44 ticks) | cert l / r / b | KEEP retain(W1) | fresh W1 all families |
|---|---|---|---|
| DSLOW, DFAST | 8 / 7 / 5 of 8 | 56/60 | 16/20 |
| DFAST, DSLOW (order) | 0 / 0 / 1 | | |
| DSLOW, DFAST, PE 4 | 6 / 4 / 2 | 28/36 | 8/12 |
| DSLOW only | 5 / 8 / 5 | 42/54 | 9/18 |
| DSLOW, DLANE (shipped in §23; NOT the rule's pick, see §24) | 8 / 8 / 8 | 54/72 | 14/24 |
| **DSLOW, DLANE, DTRIAL (the §22.2 rule's pick, shipped from §24)** | **7 / 7 / 6** | **53/60** | 14/20 |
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
PREDICTION for the held-out run (s22.3): W5 passes K1 and fails K2 (W1 kept
~65-80%); W6 fails K1 (~40-50%). The held-out numbers are reported as measured.

## 23. Results — W5 / W6 on the flow convention, retention armed (lane w5w6-flow, 2026-10-03)

Pre-registration: §22 (commit 88cc843a) and the §22.4 pick addendum (commit
8c3281de), both committed before the held-out run.

> **Superseded for W5 by §24 (2026-10-04).** The W5 config measured below
> (DSLOW, DLANE) is NOT the §22.2 rule's pick; the rule picks DSLOW, DLANE,
> DTRIAL (§24.1). The W5 numbers in this section stay as measured for the
> DSLOW, DLANE config; W5 now ships the rule's pick, measured in §24. W6 is
> unchanged. Harness: the twin
(`w56/`, byte-exact `demo/engine.js` with this lane's engine rule), checked
log-for-log against CampaignPathSim (K5 below).

### 23.1 What shipped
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

### 23.2 Held-out (seeds 700-739 per line, never used before)

| criterion | W5 ladder / ring / balanced | W6 ladder / ring / balanced |
|---|---|---|
| **K1** certification >= 90% per line | 39/40, 40/40, 37/39 (97.5 / 100 / 94.9%) **PASS** | 22/40, 26/40, 6/39 (55 / 65 / 15%) **FAIL** |
| **K2a** KEEP retain(W1) calls passed | 94/117, 101/120, 67/111 (80 / 84 / 60%) **FAIL** | 36/66, 68/78, 6/18 (55 / 87 / 33%) **FAIL** |
| **K2b** certified buds passing every fresh W1 family | 27/39, 33/40, 16/37 (69 / 83 / 43%) **FAIL** | 11/22, 22/26, 1/6 (50 / 85 / 17%) **FAIL** |
| **K4** fresh Trial-family draws (median of 16) | 16, 16, 16 | 15, 16, 15 |
| median training races, all parents (§24.4: the label was "certified buds"; certified-only W5 864 / 304 / 848) | 1,120 / 304 / 864 | 2,672 / 1,200 / 4,176 |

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

The §22.4 prediction (W5 passes K1 and fails K2 with W1 kept ~65-80%; W6
fails K1 at ~40-50%) held: W5 K1 passed, W1 kept 66-75%; W6 certified 45%
pooled (54/119).

### 23.3 K5 — chain confirmation (CampaignPathSim, PS_WORLDS = 49)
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
to the 44-tick budget). Under a 30M block, so declared, not failed (§22.3).
The twin script prints a world's DONE line before its KEEP lines and the
sim prints them after; the diff normalizes that print order.

### 23.4 Deviations (declared)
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
6. **W5 pick (declared 2026-10-04, review of lane w5w6-flow).** The §22.2
   rule selects DSLOW, DLANE, DTRIAL (min 6 is within 2 buds of 8; KEEP
   53/60 = 88% beats 54/72 = 75%); this section shipped and measured
   DSLOW, DLANE. No reason was recorded: the rule was misapplied. Corrected
   in §24 (the rule's pick ships, measured on the same held-out seeds).

### 23.5 Owner flags (lane w5w6-flow)
1. **W6 fails K1 on held-out: 55 / 65 / 15% per line** (balanced 6/39).
   Without retention the old field certified 100% but kept W1 in 2%; with
   the flow rebuild and retention armed, certification and W1 health trade
   off. Every W6 geometry, mode and engine variant screened is at or below
   the pick (§22.4).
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
7. **Interaction with the verb-learning lane's learner fix**: re-measure
   after merge.
8. **Negative results documented** (§22.4): W6 west / north / south /
   goo-backed / loop pockets, on-route plots, EVENT_COUNT PARK, anchor mask,
   W1-mode rehearsal, the W1 refresher.
9. **A graduating W5 DLANE probe costs up to 25.6M gas** (9 of 169 W5
   probes over 24M on chain; under a 30M block). Fewer W5 review races is
   the obvious lever; not measured.

## 24. W5 pick-rule correction (lane w5w6-flow-v2, 2026-10-04) — PRE-REGISTRATION

Written and committed BEFORE any run of the corrected pick on calibration
seeds 24-39, on held-out seeds 700-739, or on chain.

### 24.1 The finding (review of lane w5w6-flow)
The §22.2 pick rule (committed in 88cc843a before any calibration run) is:
the highest min-over-lines certification; within 2 buds of it, the higher
KEEP pass rate; then the fewer median training races. Applied to the §22.4
W5 table:
- highest min-over-lines: DSLOW, DLANE (8 / 8 / 8, min 8);
- within 2 buds of 8 (min >= 6): DSLOW, DLANE (KEEP 54/72 = 75%) and
  DSLOW, DLANE, DTRIAL (7 / 7 / 6, min 6, KEEP 53/60 = 88%); every other
  candidate has min <= 5;
- the higher KEEP pass rate: **DSLOW, DLANE, DTRIAL**.

Raw: scratch `w56/r/g8_w5lane.txt` and `w56/r/g9_w5a.txt`. The lane shipped
DSLOW, DLANE and recorded no reason; §23.4 did not declare it. It was a
misapplication of the pre-registered rule (an undeclared deviation). The W6
pick does follow the rule (harvest 60: KEEP 36/39, beats harvest 100 at
28/42 and FFIELD + FTRIAL at 14/27).

### 24.2 Remedy (decided now)
The rule decides. **W5 ships the rule's pick: rungs DSLOW, DLANE, DTRIAL**
(FlowTracks lessons, seed 0 each; the DTRIAL lesson is the third rung, its
8-draw probe pool is DTRIAL seeds from 100 and the 16-draw pooled Trial is
DTRIAL seeds from 1000, every pool tile-distinct from all three rungs).
Everything else is unchanged from §23.1 (>= 1 delivery per probe race and per
pooled Trial race, 6 of 8, 44 ticks, sources W1, rehearsal 1 in 8, retain 8).
This ship decision is fixed before any held-out number of the rule's pick
exists; it does NOT depend on how the held-out numbers compare with §23.2's.
If the owner prefers DSLOW, DLANE after seeing both, that is an owner
override and is recorded as a deviation from §22.2.

### 24.3 Runs and pass/fail (the §22.3 numbers, unchanged)
1. **Reproduction** (calibration seeds 0-7): re-run `g8_w5lane` and `g9_w5a`
   with this worktree's engine; the twin is deterministic, so both summary
   lines must match §22.4 exactly. A mismatch is reported and the §22.4 table
   corrected.
2. **Calibration check** of the rule's pick on seeds 24-39 (16 per line), as
   §22.2 prescribes for the pick. Reported.
3. **Held-out** PathSim seeds 700-739 per line (the §22.3 population). The
   same seeds were used for the §23 config; the rule's pick was fixed from
   calibration data only, so they still confirm it independently. Judged:
   K1 >= 90% certification per line; K2 >= 90% of KEEP retain(W1) calls pass
   AND >= 90% of certified buds pass every fresh W1 family; K3 controls
   certify in <= 1% of attempts per arm pooled over lines (arms: memorizer on
   rung 1 / rung 2 / rung 3 (the DTRIAL lesson), OFF, BLANK, GEN; 8 buds per
   line per arm); K4 fresh Trial-family draws reported.
4. **K5 chain**: CampaignPathSim seed 700 per line, PS_WORLDS = 17 (W1 + W5;
   W6 is unchanged and was confirmed in §23.3), log-identical to the twin;
   gas per call < 24M, a call between 24M and 30M declared.

Prediction (from calibration only): certification lower than §23's
(calibration 20/24 vs 24/24), so K1 may fail on a line; KEEP higher
(calibration 88% vs 75%) but K2 most likely still fails (< 90%); median
training races up roughly 3-4x (calibration 3,072 vs 848).

### 24.4 Results (lane w5w6-flow-v2, 2026-10-04; raw: scratch `w56v2/r2/`)
Harness: the §23 twin (`w56v2/`, byte-exact `demo/engine.js`), unchanged
except that the W5 default config is now the rule's pick.

**1. Reproduction (calibration seeds 0-7).** Both §22.4 rows reproduce
exactly: DSLOW, DLANE `cert 24/24 [8,8,8], KEEP 54/72, fresh W1 14/24,
races 848`; DSLOW, DLANE, DTRIAL `cert 20/24 [7,7,6], KEEP 53/60, fresh W1
14/20, races 3,072` (`rep_g8_w5lane.txt`, `rep_g9_w5a.txt`). The rule's
reading in §24.1 stands.

**2. Calibration check, seeds 24-39 (16 per line).** 13 / 10 / 13 of 16
certified; KEEP 36/39, 29/30, 27/39 (92/108 = 85%); every fresh W1 family
8/13, 9/10, 7/13 (24/36 = 67%). (§22.4's DSLOW, DLANE: 16/16/14, KEEP 80%,
fresh 63%.)

**3. Held-out, seeds 700-739 per line (the rule's pick).**

| criterion | ladder | ring | balanced | verdict |
|---|---|---|---|---|
| **K1** certification >= 90% | 29/40 (72.5%) | 27/40 (67.5%) | 31/39 (79.5%) | **FAIL** |
| **K2a** KEEP retain(W1) calls passed | 64/87 (74%) | 75/81 (93%) | 66/93 (71%) | **FAIL** |
| **K2b** certified buds passing every fresh W1 family | 16/29 (55%) | 24/27 (89%) | 17/31 (55%) | **FAIL** |
| **K4** fresh Trial-family draws (median of 16) | 16 | 16 | 16 | reported |
| median training races, certified buds / all parents | 2,480 / 4,512 | 1,488 / 2,704 | 2,096 / 2,624 | |

Side by side with §23.2 (DSLOW, DLANE, same seeds), pooled over lines:

| | DSLOW, DLANE (§23) | DSLOW, DLANE, DTRIAL (rule's pick) |
|---|---|---|
| certified | 116/119 (97%) | 87/119 (73%) |
| KEEP retain(W1) | 262/348 (75%) | 205/261 (79%) |
| fresh W1, every family | 76/116 (66%) | 57/87 (66%) |
| median training races, certified | 864 / 304 / 848 | 2,480 / 1,488 / 2,096 |

The §24.3 prediction held for direction: certification dropped and K1 now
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

- The rung-1 driller that certifies is the same bud as in §23.2 (ladder,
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
diff normalizes that print order, as in §23.3.) Max gas per call: W5 probe
**29.27M**, retain 12.6M, pooled Trial 19.0M (W1 probe 22.1M, Trial 20.4M).
**31 of 853 W5 probes exceed 24M**: 18 graduating DLANE probes (max 25.86M)
and 13 graduating DTRIAL-lesson probes (max 29.27M). All under a 30M block,
so declared, not failed (§22.3), but the largest leaves 0.73M of headroom.

### 24.5 What ships, and why
W5 ships the rule's pick, DSLOW, DLANE, DTRIAL, as fixed in §24.2 before
these numbers existed. On held-out it fails K1 (67-80%), K2 (71-93% KEEP,
55-89% fresh W1) and K3 (two driller arms, 3.6% and 4.2%). The §23 config
(DSLOW, DLANE) measured better on K1 (95-100%) with the same W1 retention
(66% fresh) and failed K3 on one arm. Switching back is an owner decision
(owner flag 10); it would be recorded as a deviation from §22.2, with this
section as its measured reason.

### 24.6 Other fixes in this lane (review of w5w6-flow, non-blocking)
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
- **§23.2 label.** The "median training races (certified buds)" row was
  the median over all parents. Relabelled; the certified-only W5 medians
  are 864 / 304 / 848.

### 24.7 Owner flags (lane w5w6-flow-v2)
10. **W5 pick: rule vs measured.** The §22.2 rule's pick (shipped) fails
    K1 on held-out (72.5 / 67.5 / 79.5%) where DSLOW, DLANE passed
    (97.5 / 100 / 94.9%), with W1 kept no better (66% fresh either way).
    Switching back is an owner override of §22.2.
11. **W5 K3 fails on two arms** (DSLOW driller 3.6%, DTRIAL-lesson driller
    4.2%): a Trial-family lesson as a rung makes the pooled Trial an
    in-family test.
12. **W5 probe gas 29.27M** (31 of 853 probes over 24M on chain; the
    graduating DTRIAL-lesson probe is the largest). Under a 30M block by
    0.73M. Fewer review races, or a tick budget under 44, are the levers;
    not measured.
13. **Multi-car HARVEST WORK DONE** (§24.6): only the last harvester
    finishes; partners idle to maxTicks.
Flags 1-9 of §23.5 stand. The W5 lines of flags 2, 3 and 9 are superseded
by flags 10-12.

### 24.8 Sizes and tests (2026-10-04)
WorldCampaign 24,167 B, PocketGP 24,164, QRulesV1 24,086, BrainStore
23,510, WagerEscrow 23,876 (all under 24,576). Default suite in sparse
groups: [A-F] 116, [G-Q] 116, [R-Z] 274 tests, all pass (the [A-F] run
first failed DemoParity's 9 tests only because the untracked
test/parity/out/ directory did not exist in the fresh worktree; re-run
9/9). `node test/demo-parity.js`: all 8 scenarios byte-exact, world maze
792 candidates byte-exact. demo/campaign-data.js regenerated from a
private anvil deploy (231 tracks).
