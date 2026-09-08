# Track-authoring ruleset: what makes a q-racing track fair and fun

2026-08-30. Synthesis of the measured design laws from
`research/line-spread-tracks.md`, `research/multi-start-tracks-notes.md`,
`research/scuffle-and-state-expansion.md`, and
`research/terminal-contention.md`, plus new measurements in
`test/TrackForge.t.sol` (results section at the bottom). Audience: (a)
first-party tier/venue track authors, (b) the Workshop player track builder
(`src/Workshop.sol` → `TrackManager.addTrack`).

Engine context these rules assume (do not relitigate — all measured):

- The observation is a 4-direction LOCAL-TEXTURE hash, not a position: 7
  flag values per direction (Wall/Sticky/Boost/Finish/Normal/Opponent/Paint),
  ≤7⁴ = 2401 states, x/y never enter the key (`QRaceEngine.sol` `stateHash`,
  D12 header note). Identical local texture ⇒ identical state ⇒ one policy.
- Reward shaping follows BFS-from-finish progress
  (`TrackManager.sol:92-96`; `progress = max(0, minStart − dist)`).
- Training is SOLO; D13 round-robins the training start via `seed %
  numStarts` ONLY on tracks where `TrackManager.equidistantStarts` is true
  (`QRaceEngine.sol` D13 note; `TrackManager.sol:113-119`).
- Races shuffle start slots per seed (D10), resolve contested tiles by
  merit (D14, `cfg.contentionMode=1`, wired for all tiers), and settle
  residual dead-heat duels first-to-2 (D16 `cfg.bo3Duels`, wired at all
  non-training venues). Steps price every delay exactly
  (`test/RankTick.t.sol` invariant — a goo skip, wall bounce, or duel loss
  each cost exactly 1 step).

Tile byte encoding (`TrackManager.sol:9-17`): bit0 wall, bit1 sticky/goo,
bit2 finish, bit3 start; high nibble = speed (1 normal, ≥3 boost, 0 = PAINT:
road physics, visually/observationally distinct — D12 flag 6).

---

## HARD RULES (violations produce unfair or broken tracks)

### H1. No mirrored same-texture segments that demand opposite actions

Two corridors with identical local texture alias into ONE Q-state; if their
optimal actions differ, no deterministic policy can be right at both — the
track is *unlearnable*, not merely hard.

- Evidence: `research/line-spread-tracks.md` §"Why one line dominates" pt 2
  (symmetric untextured ring unlearnable; alias-conflict is the measured dud
  mechanism — LEGEND 2/6 duds vs textured VENTURI 0/10).
- What breaks: dud-rate explosion; players buy brains that cannot finish.
- Fix: the paint DIRECTION-PARITY rule — paint (0x00) every leftward/upward
  segment, leave rightward/downward plain, so each direction-class owns its
  observation states (`test/QuadSim.t.sol:9-13` header; QUADSTART 5/6 and
  QUADSTART-M 6/6 converged where the unpainted equivalent duds — measured
  again here: negative control SYMBARE, results below).
- Machine-checkable: PARTIALLY. `Learnability.aliasPct` (`src/MazeGen.sol`)
  measures state collisions but under-credits paint texture: the shipped,
  measured-learnable QUADSTART/QUADSTART-M score aliasPct 75/73 — far above
  Workshop's `MAX_ALIAS_PCT = 25` (`src/Workshop.sol:32`) — because aliasPct
  counts cells sharing a state hash without asking whether the aliased cells
  *want different actions*. Direction-parity makes aliases action-compatible
  (all painted cells are "move left/up" cells). A conformance-grade check
  needs a sim (convergence streams); an addTrack-grade check could at best
  test "no two open cells with identical state hash lie on BFS-shortest
  paths in opposing directions" — not currently implemented.

### H2. Multi-car venue tracks need one start PER CAR, all exactly par

Single-start multi-car fields INVERT skill: everyone spawns on one cell, the
tick-1 pile-up cascade punishes decisiveness, and hesitation wins.

- Evidence: `research/scuffle-and-state-expansion.md` §3c table — on
  single-start LEGEND 4-car fields the weak car finished last 0/200 (random
  would be 50/200); quad-start tracks with D14 take weakLast to ~41%.
  Reconfirmed here as negative control SINGLE4 (results below).
- What breaks: the venue is an anti-skill lottery; weak brains outperform.
- Also required: all starts EXACTLY par (`equidistantStarts == true`), or
  D13 will not rotation-train and every start beyond `starts[0]` is an
  untrained corridor — a per-race lottery (54% skill-tracking vs 70% with
  rotation, `research/line-spread-tracks.md` §TWINSTART).
- Machine-checkable: YES, fully. `starts.length/2 >= field size` and
  `TrackManager.equidistantStarts(id)` are both computed at addTrack.

### H3. Near-equal alternate lines only (BFS gap ≤ ~2; never a shortcut)

Progress shaping points along the BFS-shortest line; a strictly-longer
alternate eats −1/backward penalties near the start and stops being an
attractor. Conversely an unequal START distance is an instant-win exploit.

- Evidence: `research/line-spread-tracks.md` §"Why one line dominates" pt 3
  (near-equal requirement); VENTURI's 19-vs-21 fork measured learnable both
  sides. `research/multi-start-tracks-notes.md` "Trap 2": a corner-walk
  placer once produced a start at BFS distance 1 — instant win.
- What breaks: gap too big ⇒ the long line is never learned (dead geometry
  or, mid-race, a trap); start-distance asymmetry ⇒ built-in handicap that
  the D10 shuffle turns into a per-race lottery.
- Machine-checkable: YES for starts (equidistantStarts). PARTIALLY for
  alternate lines: addTrack's BFS already computes per-cell distance; a
  "second-shortest disjoint path within k of par" check is implementable
  on-chain but not built. Line *attractiveness* needs a sim.

### H4. No cost-free co-passage (wide finishes, capacity/overlap tiles)

Any geometry or mechanism that lets two contenders occupy the same
progress-critical tile without one eating a step converts terminal
contention into same-step co-finishes, and the winner falls out of the D8
seeded rank tie-break — an invisible coin flip.

- Evidence: `research/terminal-contention.md` finding 3 (D15 no-contact:
  late-duel races 192→1 but 149/200 races decided by the D8 coin;
  pre-registered disqualifier C4) and finding 4 (capacity-k tiles dominated
  by the same measurement — the lottery relocates, it does not die).
- What breaks: races look decisive but are settled by hidden PRNG; betting
  on them is dishonest.
- Corollary for geometry: single-width final approach and ONE finish tile
  on the racing line. Mid-race merges are fine — D14 converts an earned
  lead there; it is the *terminal* tile that must stay contested-at-cost.
- Machine-checkable: PARTIALLY. Finish-tile count and finish-adjacent open
  cell count are trivially checkable at addTrack; "co-passage" via parallel
  equal-length final corridors needs the topTies sim metric.

### H5. The track must be solvable and every start must reach a finish

- Evidence: enforced today — `TrackManager.addTrack` reverts "no finish",
  "no start", "start unreachable" (`TrackManager.sol:61,84,89`); Workshop
  publish inherits it (`src/Workshop.sol:97`).
- Machine-checkable: YES — already enforced on-chain.

### H6. Par must fit the tick budget with exploration headroom

`MAX_TICKS = 100` (`QRaceEngine.sol:86`). An eps-noisy car pays ~1 extra
step per deviation; training at eps 90→15 needs to reach the finish often
enough to propagate reward. Long pars also shrink the eps-12 clean-run
probability (~0.88^par), which is the SKILL signal — but past ~⅓ of the
tick budget, duds and DNFs dominate instead.

- Evidence: shipped pars run 10-19 (`script/TrackData.sol`); the searched
  budgets and dud rates all come from this band. QMFORK15 (par 12, longer
  arms) already showed 1/6 training-order duds at budget 560 (results
  below). No track above par ~20 has ever converged in the corpus.
- Machine-checkable: YES — `fastestTickTime` is computed at addTrack;
  bound it (recommended: 8 ≤ par ≤ 24).

---

## SOFT GUIDANCE (fun vs boring — judgment with measured anchors)

### S1. Give every venue track texture-distinct NEAR-EQUAL alternate lines

Par quantization is the residual skill-cap: when every clean line is exactly
par, clean runs tie EXACTLY, the terminal duel is a genuine dead heat, and
weakLast stalls (~41% on QUADSTART-M under D14 —
`research/terminal-contention.md` finding 2 and "Open"). A near-equal (+1
or +2) texture-distinct alternate line lets navigation-quality differences
show up as finishing-TIME differences.

- Anchor: VENTURI (19/21 fork) — 76% skill-tracking on gap≥1 pairs, 0/10
  duds (`research/line-spread-tracks.md` results table). New quad-track
  measurements in the results section below.
- Boring failure mode: single-corridor tracks where all converged brains
  run the identical line — healthy-vs-healthy is a 44-53% coin flip.

### S2. Boost pads go ON the racing line

- Evidence: D9 note (`QRaceEngine.sol` header ~:179-185): pads on the line
  raised convergence on 3 of 4 maps (60→90%, 80→100%) and cut one map's
  laps 22%; pads OFF the line are a wash or worse.
- Judgment: a pad on one of two near-equal lines is a legitimate risk/reward
  texture (it also makes that line observationally distinct, serving S1).

### S3. Goo is a fee, not a wall — use it beside the line as texture

Goo costs exactly its skip-steps (RankTick invariant), so goo BESIDE a
corridor is free texture (it appears in the observation without being
entered), and goo ON an alternate line is a calibrated toll.

- Evidence: VENTURI's goo stripes are never on a line, only beside it
  (`research/line-spread-tracks.md` §VENTURI); TWINSTART's descent goo
  distinguishes the two final approaches.
- Caution: goo pockets reachable by one greedy deviation from the line act
  as noise amplifiers — good for weak-vs-strong separation (that is the
  QMGOO experiment below), bad taste if overdone (a minefield reads as
  random punishment to players).

### S4. Prefer mid-race merges over 4-way terminal collisions

D14 makes contested mid-race tiles convert earned leads; a merge at ~par/2
gives the loser recovery room and produces visible position battles. A
4-way simultaneous merge AT the finish maximizes dead-heat drama but caps
skill (all-par quantization, S1).

- Evidence: QUADSTART (center merge) vs QUADSTART-M (pair-merge mid-race)
  measured nearly identical weakLast (~37-41%) — geometry alone did not fix
  the terminal duel; D14+near-equal-lines is the working combination
  (`research/scuffle-and-state-expansion.md` §3c,
  `research/terminal-contention.md`).

### S5. Corridor width 1 is the default; widen only with distinct texture

A width-2 untextured corridor gives two same-state columns (H1 hazard) and
enables side-by-side co-running (H4 hazard at the terminal end). If a wide
section is wanted for overtaking drama, paint one lane (D12 flag 6) so each
lane owns its states — the MULTILANE scuffle track pattern
(`research/scuffle-and-state-expansion.md` §3, outer lane paint-marked).

### S6. Budget guidance: 400-560 episodes, more starts ⇒ more budget

D13 rotation splits the budget across starts (~budget/starts episodes per
corridor). 4-start tracks converged 5-6/6 at 400-480; the 15x15 par-12
4-start wanted 560. Do not overshoot: budget 640 measurably COLLAPSED a
converged brain (overtraining, `test/D13Probe.t.sol` note in
`research/scuffle-and-state-expansion.md` §3c).

---

## Workshop validation: what the contract can and cannot enforce

Today `Workshop.publish` (`src/Workshop.sol:89-107`) enforces: solvability
(via addTrack reverts, H5), `aliasPct ≤ 25`, and a 5/day publish cap.

### Tier A — enforceable at addTrack/publish time (pure functions of tiles)

| check | rule | status |
|---|---|---|
| ≥1 finish, ≥1 start, all starts reach finish | H5 | ENFORCED (`TrackManager.sol:61,84,89`) |
| dims ≥3x3, tiles length = w*h | — | ENFORCED (`TrackManager.sol:51`) |
| `equidistantStarts` required when starts ≥ 2 | H2 | NOT enforced — recommended for any multi-start publish; without it D13 will not rotate and extra starts are untrained lotteries |
| start count ∈ {1, 2, 4} matching venue field size | H2 | NOT enforced — Workshop races are 2-car (player+ghost, `Workshop.sol:130-135`); a venue tag could bound it |
| par bounds (8 ≤ fastestTickTime ≤ 24) | H6 | NOT enforced — one-line check on the addTrack return |
| single finish tile on the racing line | H4 | NOT enforced — count F_FINISH bytes |
| wall ratio / open-cell count bounds | anti-degenerate | NOT enforced — e.g. open cells ≥ 2·par (room to race) and ≤ 60% of grid (not an empty field, which is one giant aliased state) |
| boost pads only on cells with progress > 0 | S2 | NOT enforced — cheap loop over tiles |
| aliasPct ≤ 25 | H1 proxy | ENFORCED but MISCALIBRATED for paint: rejects the measured-learnable QUADSTART family (75/73) while the alias-CONFLICT that actually breaks learning needs action-compatibility, not hash-uniqueness. Recommendation: exempt paint tiles from the alias count (paint exists precisely to disambiguate), or replace with a direction-parity-aware variant; keep 25 for unpainted submissions. |

### Tier B — needs a simulation (client-side pre-flight or curation job)

- Convergence: ≥5/6 independent training streams finish greedily from ALL
  starts at the venue budget (the `allStartsFinishOn` gate in
  `test/TrackForge.t.sol`). Start placement changes learnability even with
  identical walls (`research/multi-start-tracks-notes.md` "Trap 1"), so
  this must run on the FINAL layout, starts included.
- Dud rate, weakLast, slot fairness (25±5%/slot via 4 clones), topTies
  (relocated-lottery detector), late-duel share.
- The Workshop already has the right social fallback: usage stats + finish
  rates surface bad tracks and sort them out of view (`Workshop.sol:24-30`).

### Tier C — judgment calls (author/curator taste)

- Whether an alternate line is *interesting* vs merely present (S1).
- Goo density and placement taste (S3), merge drama (S4), theme/visuals.
- Whether a track is fun to WATCH — late position changes, comebacks.

---

## Results: TrackForge corpus (test/TrackForge.t.sol, 2026-08-30)

Protocol: 6 brains/track, plain `trainOnB` (D13 rotates starts on
equidistant tracks), eps 90→15 decay, alpha 0.1; convergence bar =
`allStartsFinishOn` (4 clones, all must finish greedily). Field cells: 200
races, paired keccak-derived seeds, `contentionMode=1` + `bo3Duels=true`
(production tier physics; 2-car duels legacy contention + bo3 = money-venue
physics). SLOTFAIR = 4 clones of one brain (isolates the D10 slot draw);
WEAKLAST = 4 clones, entrant 3 at eps 12 (isolates the noise handicap);
BRAINSPREAD = 4 distinct converged brains (line/skill diversity).

### Four-start tier candidates (+ shipped reference, same protocol/seeds)

| track | grid | par | conv | SLOTFAIR wins/slot (200) | BRAINSPREAD e0..e3 | weakLast | weakWins | lateDuels | topTies |
|---|---|---|---|---|---|---|---|---|---|
| QSM-REF (shipped QUADSTART-M) | 13x13 | 10 | 6/6 | 41/59/56/44 | 47/49/47/57 | 89 (44.5%) | 23 | 193/200 | 0 |
| QMFORK (+2 paint detour pockets) | 13x13 | 10 | 6/6 | 39/53/46/62 | **72/22/59/47** | 78 (39.0%) | 31 | 174/200 | 0 |
| QMGOO (+2 goo detour pockets) | 13x13 | 10 | 6/6 | **47/52/50/51** | 56/45/55/44 | **93 (46.5%)** | 24 | 191/200 | 0 |
| QMGAUNT (goo gauntlet flanks) | 13x13 | 10 | 6/6 | 42/49/60/49 | 50/44/37/69 | 82 (41.0%) | 33 | 184/200 | 0 |
| QMFORK15 (15x15, longer arms) | 15x15 | 12 | 5/6 | **48/54/50/48** | 51/42/53/54 | 86 (43.0%) | 26 | 193/200 | 0 |

All aliasPct: QMFORK/QMGOO 77, QMFORK15 81, QMGAUNT 56 vs shipped
QUADSTART 75 / QUADSTART-M 73 — every measured-learnable painted quad is far
above Workshop's 25 cap (see Tier A note on miscalibration).

### Two-start venue candidates (2-car duels, legacy contention + D16 bo3)

| track | par | conv | fasterWins (eps4 vs eps12) | equalWins (eps4/eps4) |
|---|---|---|---|---|
| TWIN-REF (shipped TWINSTART) | 13 | 6/6 | 537/900 = 59.7% | 417/900 = 46.3% |
| TWINFORK (+2 paint detour pockets) | 13 | **6/6** | **593/900 = 65.9%** | 442/900 = 49.1% |

### Reading the numbers

1. **The par-quantization ceiling on weakLast is ROBUST to pocket/flank
   texture.** Four geometries bracketing the design space (paint pockets,
   goo pockets, goo flanks, longer arms) all land weakLast 39-46.5% against
   a 44.5% same-protocol baseline (±3.5pp binomial noise at n=200). The
   clone-isolated eps-12 handicap is dominated by the ~0.88^par clean-run
   probability, exactly as `research/terminal-contention.md` finding 2
   predicted — avoidable off-line hazards cannot amplify it, because a
   converged policy simply never samples them and each deviation already
   costs its step regardless of what it bounces off. QMGAUNT (deviations
   cost ~3 via goo skip instead of ~1 via wall bounce) was the strongest
   amplification attempt and did not move the number: REFUTED as a lever.
2. **What geometry DOES buy is brain-quality differentiation.** BRAINSPREAD
   (4 distinct converged brains) is flat on the shipped par-quantized
   QSM-REF (range 10/200) but spreads to 50/200 on QMFORK (72 vs 22 wins):
   with near-equal alternate lines, converged brains genuinely differ in
   line quality and the D10-shuffled field converts that into win-rate
   slope — the 4-car analogue of VENTURI's 76% pair result. Note QMFORK's
   BRAINSPREAD dispersion is brain identity, not slot bias (its 4-clone
   SLOTFAIR stays 39-62).
3. **On 2-car venues the fork texture works as designed**: TWINFORK lifts
   skill-tracking +6.2pp over the shipped TWINSTART under identical
   protocol (65.9% vs 59.7%) with 6/6 convergence.
4. **topTies = 0 in every 200-race cell**: with D14 merit + D16 bo3, no
   race in 2,000+ was settled by the hidden D8 coin — the H4 metric is
   clean on all corpus tracks.

### Recommendations

- **Promote QMGOO for a 4-car tier** (STREET or PRO successor): the only
  quad candidate passing all three pre-registered bars — 6/6 convergence,
  the cleanest slot fairness measured on any quad (47/52/50/51, a textbook
  25±1.5%), and the corpus-best weakLast 46.5%.
- **Promote QMFORK15 for a top-tier venue** (ELITE/LEGEND class): bigger
  grid, par 12, excellent slot fairness (48/54/50/48), weakLast 43%; its
  5/6 convergence at budget 560 prices the tier's higher stakes (one
  training-order dud per 6 is the measured LEGEND-class rate anyway).
- **QMFORK is the brain-differentiation special — hold pending a fairness
  re-measure.** Best-in-corpus BRAINSPREAD (skill slope among healthy
  brains) but one slot-fairness cell at 62/200 (31%) sits just outside the
  ±5% bar; re-run at n=400 before promoting (binomial noise at n=200 is
  ±3.5pp, so 31% is 1.7σ — plausibly noise, not proven).
- **QMGAUNT: do not promote.** No weakLast gain to pay for its extra
  visual/mechanical complexity; keep it in the corpus as the measured
  refutation of the hazard-amplification idea.
- **Promote TWINFORK for the 2-car wager/daily venues** over the shipped
  TWINSTART: +6.2pp skill-tracking at equal convergence and par. The
  head-to-head drama (bo3 duels) is untouched — equalWins stays ~49%.
- **Builder templates (Workshop):** ship QMGOO and TWINFORK as the starter
  templates players clone, since both pass every machine-checkable bar in
  Tier A; ship SYMBARE (below) as the documented anti-example in the
  builder UI's "why was my track rejected" help.

### Negative controls

Both rule-violating tracks failed exactly as the ruleset predicts:

- **SYMBARE (violates H1)** — the QUADSTART pinwheel with every paint tile
  replaced by plain road (a clean rotationally-symmetric untextured quad;
  aliasPct 70, equidistant, par 10, structurally valid): **0/6 brains
  converged** at the same budget where the painted QUADSTART family goes
  5-6/6. Every brain DNF'd from at least one start (maxSteps 100 = tick
  cap). Direction-parity paint is not decoration; it is the difference
  between learnable and unlearnable on symmetric multi-start geometry.
- **SINGLE4 (violates H2)** — the shipped LEGEND (4 clustered UNEQUAL
  starts, equidistantStarts=false, so D13 cannot rotate) raced 4-up with
  distinct brains, entrant 3 at eps 12: **weakLast 13/200 (6.5%) and
  weakWins 81/200 (40.5%)** — the weak car is the single most likely WINNER
  of the race. The start pile-up inverts skill even harder than the prior
  session's 0/200-weak-last measurement suggested: hesitation dodges the
  tick-1 collision cascade while the confident cars trade duel losses.
  Reconfirms `research/scuffle-and-state-expansion.md` §3c with D14+D16 on.
- **Bonus engine finding from the first SINGLE4 attempt**: racing 4 CLONES
  of one brain on LEGEND's clustered starts livelocks into 3+ conflicts per
  tick and overflows the engine's rps event buffer — sized for 2 duels/tick
  at `QRaceEngine.sol:735` (`maxTicks * 3 * 2`) — with a panic 0x32 that
  reverts the whole race. Worked around in the harness (distinct brains +
  try/catch in `weakDistinctOn`); flagged for an engine fix (buffer should
  size as `maxTicks * 3 * (numCars-1)` or bound-check writes). A 4-car tier
  race with 3 copies of a popular ghost brain could in principle hit this.

### Protocol caveats

Single training schedule and budget per track; 6 brains/track; n=200 cells
(±3.5pp); clone-isolated weakLast is a NOISE handicap, not a brain-quality
handicap (distinct-brain quality differences are the BRAINSPREAD column).
Seeds are keccak-derived and fully deterministic; re-run after any engine
constant change, per the standing fairness-sim caveat. Harness:
`test/TrackForge.t.sol` (forge test --match-contract TrackForge -vv).

## Wired 2026-08-30 (owner ruling)

- QMGOO and QMFORK15 promoted: registered in script/TrackData.sol and wired as
  tiers 3 and 4 in script/Deploy.s.sol (ELITE/LEGEND stay registered,
  back-compat only). train-rivals.sh tier-3 player budget lifted 400 -> 480
  (QMGOO's measured 6/6 budget); tier 4 stays 560.
- TWINFORK promoted for the 2-car wager venue via PocketGP.setDuelTrack +
  Wagers fallback routing (TWINSTART was registered but never selected by any
  venue — Wagers/Tournament read tierTrack; this is the wiring it was missing).
- Workshop gate recalibrated per the Tier-A recommendation: Learnability's
  stateHash is now paint-aware (engine-exact flags), conflicts require
  DISJOINT optimal-move sets (action-compatibility), and the cap is two-tier
  (25 unpainted / 40 paint-accented). Measured: QUADSTART 31, QUADSTART-M /
  QMGOO / QMFORK15 / TWINFORK 0 — all pass; SYMBARE 70 — still fails.
  Tier-A structural gates added (par 8-24, one finish, {1,2,4} starts,
  equidistant required at 4 starts). Pinned in test/WorkshopGate.t.sol.
- The rps event-buffer overflow ("Bonus engine finding") is FIXED: sized to
  n-1 contentions/tick (QRaceEngine.sol runRace); regression in
  test/BufferOverflow.t.sol reproduces the 900-byte 4-clone pile-up.
