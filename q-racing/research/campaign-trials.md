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
3. The Trial is not gated on graduation (prodigies may certify early);
   gate it if you want the curriculum mandatory.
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
