# Q-Racing Dev Notes — running log

Living file (owner directive 2026-09-04): UI suggestions, art direction,
product nudges, and implementation notes that arise during research/build
sessions get APPENDED here, dated, so they survive the session. Not a
spec — a queue. Graduate items into real specs/issues when they get built.

## UI / UX queue

- **~~Birth (budding) animation~~ SHIPPED 2026-09-27 (ui/app.js
  `playBirthAnim`/`drawBirth`)** (owner 2026-09-04): a water droplet
  drips down from a universal sphere of energy, hits the ground as a
  puddle, and forms into the pet. Literalism available to the artist:
  the sphere IS the parent's frozen weights — every droplet the same
  water; the mutation is the splash. (evolution-tree.md)
  Shipped as a ~2.5s petCanvas scene driven by drawPet's 33ms tick
  (sphere -> droplet swells/falls -> splash crown + puddle -> pet grows
  out of the puddle with squash-and-stretch). Tap skips; prefers-reduced-
  motion = instant. Hooked on hatch (createPet, incl. the demo onboarding
  step) and on naming a bred foal (no-op if the pet canvas is off screen,
  e.g. still in the parlor). Pure presentation, no state.
- **Lever readouts as first-class UI** (training-levers.md, owner:
  training must be experiments with levers, not grind):
  - Rung-speed meter: races-to-gate on the current rung — the signal
    that near-perfectly predicts imprint quality (finding #12). "Fast
    rung = keeper, slow rung = re-imprint" should be READABLE at a
    glance, e.g. a growth-rate sparkline per bud.
  - Probe/Trial score history per bud (free to attempt, rotating
    seeds) — the "am I a prodigy yet?" button, prominent from mid-arc.
  - Sibling spread view: the 9 slots side-by-side with their probe
    scores/styles so choosing which to keep is a real comparison.
  - Teaching-style PRESETS (calm/bold/etc. bundling alpha+eps+cadence)
    as starter UX before exposing full manual levers.
    **BLOCKED on the contract surface (checked 2026-09-27):** PocketGP
    `train(id, tierIdx)` / `trainBatch(id, tierIdx, count)` take no
    alpha/eps — alpha is TABULAR_/NN_ALPHA_PPM by brain kind and eps is
    derived from the pet's Focus/Tutor upgrades — so a preset selector
    would have nothing to send. Needs a WorldCampaign-side (or new
    PocketGP) train entry that accepts lever params. The existing per-
    session "Maze IQ" line chart (renderIqVisuals, iqHist) is the only
    session readout the current data supports; no new sparkline shipped.
- **Slot board**: 9 slots per world, delete-and-rebirth affordance
  ("the sphere never runs dry" — budding unlimited, SAVING is the
  scarce act). Rebirth should feel cheap and fast; save should feel
  ceremonial (it's the 1.6M-gas commitment).
- **Tree view**: the player's lineage as an actual tree; growth nodes
  (Trial-certified, can branch) visually distinct from leaves
  (world-conquerors — valuable racers, but the line ends there).
  Certification state must be visible wherever budFromBud is offered.
- **"Ghost" in fiction, "Trial" in code**: the world's certification
  boss is presented as the Ghost in UI/story; contracts say Trial
  (name double-booked by PocketGP GHOST_ID + GhostPack).
- **~~NN policy heatmap~~ SHIPPED 2026-09-27 (ui/app.js)**: `nnQRow`/`getNNBrain` are the read paths for
  rendering a bud's policy as a per-cell heatmap (client runs the
  forward pass per cell). Replaces the tabular Q-table viewer.
  Shipped: `refreshBrain` also reads `getNNBrain(selected)` once
  (`NNBRAIN = {kind, m, cache}`, null for kind 0 / pre-NN deploys); the
  🧠 instincts overlay (`drawPolicyOverlay`) branches to
  `drawNNPolicyOverlay` for NN pets: cell color = raw max-Q over the 4
  movement columns (normalized across the track), arrow = movement argmax
  of the quantized row, opacity = margin over the runner-up; kinds 3/4
  badge cells where a verb (✦ fire / ⤒ jump / ↯ dodge) beats every move.
  The forward pass (`nnLoadModel`/`nnForward`/`nnToQRow`) mirrors
  QBrainLib for kinds 1-4 and is checked == ENGINE.chain nnQRow/9/10 over
  all 2401 observation hashes (init + full-range random weights, 0
  mismatches). Same (ctx, ts) contract, so render3d's floor texture shows
  it in 3D unchanged. A DOM legend under the canvas keys it. The demo
  serves getNNBrain/brainKind/nnQRow from ENGINE.chain; demo pets are
  tabular, so `RPC._demo.nnBrain(kind, seed)` is a dev hook to view one.
  Also fixed: the overlay now keys rows by `obsHashJS` (the engine's
  exact stateHash — boost `>= 3`, paint flag 6, crate/hurdle = wall);
  the old display hash read boost-adjacent cells differently (2-5 cells
  per tier track), so the TABULAR overlay was also missing those rows.
  Gap: the brain meters (states seen / confidence / Maze IQ) are still
  tabular-only and read 0 for an NN pet.
- **L2 replay renderer SHIPPED (2026-09-06, ui/app.js)**: the replay
  renderer now draws the L2 tile set on top of the existing P2/P3
  (crate/hurdle/heading/fire) draws. All additive, all keyed on the
  new tile bytes / reconstructed events, so every pre-L2 replay renders
  byte-identical (overlays start empty, `carrying[]` all-false).
  - **PLOT 0xD0** — 4-state harvest tile (untended dry soil / tended
    dark furrows / ripe green crop / cut stubble). State reconstructed
    client-side from the position stream, mirroring the engine: a car
    ENTERING a plot cell tends (untended->tended, stamps tendTick) or
    harvests (ripe->harvested); RIPE is DERIVED lazily at render via
    `plotDisplayState` (tendTick + ripenTicks), exactly the engine's
    `plotStateAt` discipline — no per-tick cell scan. Harvest fires a
    green leaf burst.
  - **CARRY item 0x90 / deposit 0xA0** — pickup glyph (removed from the
    `itemAlive` overlay on pickup, crate-alive style) + a persistent
    marked deposit pad; a carried-item marker rides above a holding car.
    Reconstructed from the position stream + item overlay (same
    position-changed contact gate as the engine); pickup pops, delivery
    blooms a green ring.
  - **RAM shoves** — impact ring + sparks when a car is displaced
    ACROSS/AGAINST its own facing (`alongHeading` discriminator). This
    is false-positive-proof on legacy replays: a legally-moving car
    ALWAYS steps along `DIRS[heading]`, so a non-along-heading
    displacement can only be an external shove — a normal convoy-follow
    never trips it. Reads the already-displaced positions from the
    replay; only synthesizes the FX.
  - **Reserved classes 0x50..0xC0** (BOULDER/CONDUCTIVE/BURNING/
    FLAMMABLE/DIGGABLE/HAZARD) — subtle per-class tint + faint glyph so
    launch-enabled-but-unbuilt creator content is legible instead of
    invisible black. Speed road-clamped in the tile decode to match
    `TileTable.speed` (else their high nibble would read as a boost pad).
    **"Coming soon" reading SHIPPED 2026-09-27** (runbook L2 step 4
    item 4): race view shows a COMING SOON legend chip row for every
    reserved class present on the track + a per-cell hover tooltip
    ("reserved for a future rule; plays as plain road today"); the BUILD
    palette shows the six classes as disabled "coming soon" chips with the
    same tooltip (not placeable from the builder — the client rules
    engine/alias gate would read their high nibble as a boost).
  - **~~QUEUE — replay format gaps~~ SHIPPED 2026-09-27**: the RaceReplay
    event now ends `..., bytes rps, uint8 modeFlags, uint8 ripenTicks)`
    (modeFlags bit0 carry / bit1 ram / bit2 draft, bits 3-7 reserved 0 —
    bit3 earmarked for a plot switch, but plots are track-driven with no
    cfg switch; ripenTicks = the EFFECTIVE timer, default 3 when cfg is 0).
    New topic0 `0x0dd803f4...80bd`; replayHash (keccak of (pbp, rps)) and
    the getLastRace tuple are unchanged. ui/app.js reads both (ripen from
    the replay, DEFAULT_RIPEN_TICKS only as legacy fallback; R.carryMode/
    R.ramMode explicit when flags != 0, inference fallback when 0).
    Pinned by test/ReplayMode.t.sol. The demo derives the same topic from
    demo/engine.js RACE_REPLAY_SIG (ui/NOTE-replay-migration.md).
    Original entry kept for context:
    1. `cfg.ripenTicks` is NOT carried in the RaceReplay event or
       `getLastRace`, so the client hard-codes `DEFAULT_RIPEN_TICKS = 3`.
       A plot track with a non-default ripen timer would render its
       ripe-transition at the wrong tick (cosmetic only — the harvest
       event itself is position-driven). Add ripenTicks (and ideally a
       mode-flags byte: carryEnabled/ramEnabled) to the replay surface
       if any venue ships a non-default ripen.
    2. Carry mode is inferred from the presence of item/deposit bytes
       and ram from the shove signature — both safe today (those bytes
       are authored nowhere legacy; the shove signature is impossible
       legacy) but a mode-flags byte would make it explicit.
  - **~~TECH DEBT~~ PORTED + VERIFIED 2026-09-27**: `demo/engine.js` now
    carries `ENGINE.chain`, a byte-exact JS port of QRaceEngine.runRace
    (every mode: tabular, NN kinds 1-4 inference AND training, kind-3
    strafe-fire/JUMP + legalMask9, kind-4 DODGE/deathmatch, PROMOTE 2->3
    and 3->4, crates/nova/hurdles, PLOT harvest + ripen timer, CARRY
    0x90/0xA0 + holding bit, RAM, DRAFT, reserved 0x50..0xC0 road-clamp,
    ModeSpec/buildMode + ModeCfgLib.applyMode, EVENT_COUNT scoring, D12-
    D17 duel/contention knobs, breeding, sticky LastRace readouts) plus
    TrackManager.addTrack/addRealmTrack, TileTable and a real keccak256.
    Differential harness: `forge test --offline --match-path
    test/DemoParity.t.sol` (writes test/parity/out/*.jsonl op-logs from
    the real contracts) then `node test/demo-parity.js` — 8/8 scenarios
    byte-exact (W1 tabular + all duel knobs, NN 1/2 + realm, kind 3/4 on
    W3/W4 content + deathmatch, crates/hurdles tabular, W5 carry under
    its ModeSpec, plot harvest, RAM+DRAFT, reserved classes); negative
    controls (single-line engine mutants) fail it. demo/net-local.js
    routes Workshop (creator) tracks through ENGINE.chain (validation,
    race, raw-byte getTrack) and its RaceReplay log answers the new
    topic with pre-decoded modeFlags/ripenTicks + a real replayHash.
    STILL OPEN (by choice): tier/daily/ghost/arena demo races stay on
    the LEGACY twin (rival roster tuned there; its duel is a seeded
    best-of-3 coin, not the chain Blotto bandit) — switching them is a
    product call, not a parity gap. QBrainNet.sol (frozen spike) is not
    ported (the engine does not link it).

## Product notes

- **TRIAL-BAR PHILOSOPHY RULED (owner 2026-09-05)**: bars sit at the
  STRICT edge of the measured gap. Rationale (measured): branching
  copies true parent quality (~lossless), the 3x bloodline raise-speed
  comes only from strong parents, and lenient bars are grindable under
  free retries (#32) — leniency compounds weakness down the whole
  tree; strictness costs only youth re-imprints (9 slots absorb it).
- **M5 = CHAPTER within the movement arc (owner 2026-09-05)**, with an
  in-fiction note ("some worlds speak — teach your pet to listen") and
  the payoff delivered later by an author-taught bonus realm. The
  permissionless pitch: signs are the only channel authors have to
  TEACH brains — literate lineages learn authored worlds faster
  (danger signs, honest-sign mazes, author-painted racing lines; later
  farming/deathmatch signage composing with hurdle-cover).
- **THREE FOUNDERS BORN (2026-09-05, script/data/genesis-stars.json)**:
  ladder-major (junction sprinter, 336-427 unseen), ring-major (flow
  ace 205 venturi / 976+ ladders — a TRUE specialist), balanced
  (moderate-everywhere 813-896 — honest versatility-over-mastery, the
  measured profile of non-specialized broad youth; owner may bless or
  swap this framing). Ceremony: RegisterStarters.s.sol, re-runnable.
- **STARTERS = MAJORS (owner direction)**: the three Pokemon-style
  starters are three measured playstyles — junction sprinter
  (ladder-major), flow racer (ring-major, the 211-class), balanced
  line — each fastest in different venues, propagated by branching.
- **CAMPAIGN ORDER RULED (owner 2026-09-05)**: all movement worlds
  first (W1 ladders, W2 venturi, long-haul bonuses), then JUMPING
  (3rd), then SHOOTING (4th), mixed-skill gauntlet worlds LAST
  (endgame, plateau-scored per finding #38). Sequential solo verb
  training confirmed as the shipping structure.
- **GENESIS RULED (owner 2026-09-05)**: owner mints starters; THREE
  starter lines Pokemon-style — three distinct certified stars with
  measurably different racing styles (the sibling-spread findings
  make each line genuinely different).
- **HURDLE = COVER (owner 2026-09-05)**: shots do NOT pass over
  hurdles (current implementation kept) — you can hide behind them.
  This is a deathmatch design seed: hurdles are the cover system.
- **ONE GAME — UNIFICATION RULING (owner 2026-09-05, architectural)**:
  the campaign is an EVOLUTION of the old model, not a parallel game.
  Each World is a COMPLETE SYSTEM: curriculum rungs + its own DAILY
  (fresh generator draw, earnable) + its own GHOST (wagerable — the
  challengeGhost pattern, per-world) + its Trial. Venues are
  individual races. PocketGP is, in retrospect, the original world —
  its loops are what every world now has. Build consequence: per-world
  daily + wagerable ghost land in the world layer (WorldCampaign
  companion); no PocketGP "bridge" needed — one citizenship.
- **VENUE ECONOMY RULED (owner 2026-09-05)**: entry fees in BYTES,
  SET BY THE VENUE CREATOR (unless an in-story tourney); purse split
  1st/2nd/3rd; reuse the existing wager/venue system unless something
  genuinely needs new plumbing.
- **DEATHMATCH RULED (owner 2026-09-05)**: DAMAGE model — shots deal
  damage, shots-to-kill (TTK) is an experimental dial (harder-to-hit
  => higher TTK tolerable, and vice versa; calibrate by measurement
  like everything else). Dodge/parry is a candidate SECOND verb with a
  mandatory tradeoff (e.g. 1-turn stun on use). Composes with hurdle
  = cover. Design/measure sequence: hit-rate measurement first, then
  TTK sweep, then dodge tradeoff experiment.
- **CO-OP FARMING (owner 2026-09-05)**: delegated — design proceeds
  without further ruling (mutable extension tiles + team scoring),
  owner reviews the memo.
- **JUMP-VENUE GATING (owner 2026-09-05)**: capability-flag derived
  from certification — kind<3 provably cannot jump (no jump action);
  kind-3 pets prove jumping by beating the jump world's Trial. The
  Trial IS the capability proof; venues gate on certification state,
  no DNF discovery needed.

- **Render-scale customization (owner Q 2026-09-05)**: keep the LOGIC
  grid 1-cell (collision/senses/replays/all findings are
  cell-granular; logical growth rewrites physics for zero brain
  benefit) and scale the RENDER layer freely — cells drawn 32-64px+,
  pets as detailed sprites with gear/paint/animation; appearance-map +
  paint systems are the existing customization hooks. Roguelike/
  tactics precedent: rich characters on coarse logic cells.
- **Verb-stacking clarity (owner Q 2026-09-05)**: NEW-verb stacking
  works by construction (one brain drives byte-locked + shoots 5/6 +
  jumps, verbs in separate frozen-able columns; sequential verb worlds
  lose NOTHING). Same-verb stacking (two movement families) is the
  open "majors" question. Combined-verbs experiment (one world teaches
  fire+jump together, mask 0x1F0) running — decides whether the
  campaign offers a combined Tools World or sequential W3/W4 (both end
  at the same stacked brain).

- Long-haul (10-14J) worlds certify frozen movement-certified buds
  (finding #23) — position them as BONUS/prestige content for
  certified lines, not as skill worlds.
- New-family worlds (venturi/line-spread, realms, P2/P3) are the real
  second act: frozen buds fail their Trials, and raising needs a
  family-tuned curriculum — this difficulty is the game, and the
  inverted-Ghost mode (post a boss, compete on curriculum design) is
  its competitive form.
- Genesis/launch rule: starter pets MUST be certified stock (a
  memorizer root cannot bootstrap a tree — 0/9 frozen, 0/6 raised,
  finding #22).
- Trial protocol is per-world (v1.1): bar/DNF-sentinel/tick-budget set
  at registerWorldFull; DNF sentinel must exceed the track's
  finish-step count.

## Modes groundwork (measured)

- **8-pet races: feasible today** (finding #30): engine cap is already
  n<=8, gas fits (12.6M realistic worst case vs 24M) IF tracks resolve
  contention (staggered merges/finish rows — never 8-way single-tile
  convergence), skill preserved under rotation (champ 42% first vs
  12.5% random). Mode design levers on file: ~90-tick cap, D15
  noContactTiles. VENUE CANDIDATES AUTHORED (finding #31,
  EightPetVenueSim): GOOWEAVE + BOOSTGLIDE promote as standard 8-car
  venues; PAIRMERGE v2 = elite tier @ maxTicks=60 (only track that
  discriminates among trained brains, 5/12 firsts for the deeper
  champ). Law: shared-space dud contention is the only gas hazard.
- **HURDLE tile ruling (owner 2026-09-05)**: walls stay absolute
  (never jumpable); jumping crosses a DISTINCT hurdle tile (0xE0) —
  the tile scopes the BFS/progress jump edges so no existing track
  recalculates. Verb-tile pairing: SHOOT<->crates, JUMP<->hurdles.
- **P3 GREENLIT (owner 2026-09-04)**: action-space expansion begins.
  Campaign roadmap: MORE than 2 worlds — World 3 = SHOOTING, World 4 =
  JUMPING are next. Deathmatch rides the shooting action; jump has a
  latent mechanic already measured (speed>=2 wall-jumps, gate-3 v2
  finding). Co-op farming still rides mutable extension tiles
  (owner-gated).

## Economic notes

- **FEES RULED (owner 2026-09-05)**: initial pet mint = 3 CDT; every
  budding = 1 CDT. Trials stay free.

- **Permissionless-world royalties** (owner 2026-09-04): open worlds
  likely need a track-royalty-style flow so world upkeep/development is
  incentivized — with the explicit caveat that if building worlds is
  fun enough, the incentive may be unnecessary. Decide when the open
  environment ships; the Workshop publish path is the natural hook.
- **Mint fee on ALL pet generation** (owner 2026-09-04): every bud
  mint carries the fee. Rationale: even though a daily is beaten once,
  beating the World faster means you START earning its Daily sooner —
  so speed-through-generation has real value and generation is worth
  pricing. (Composes with the measured lever economics: rebirth is the
  re-roll, ~50%/slot conquest at 4 lives — the mint fee prices the
  re-roll without touching free Trials.)

## 2026-09-27 rulings — implementation notes

- **Genesis = first-class PocketGP pet (ruling #3)**: starters hatch via
  PocketGP.initBredPet (Genesis is PocketGP.genesis; no PetNFT minter
  grant). Starter = `bred` (cooled eps-20 schedule) and NN starters are
  born GRADUATED (finding #18/#19: every post-certification TD regime
  destroys certified transfer; resumeTraining is the opt-out). Evidence:
  test/GenesisWiring.t.sol (failing-first 3/6 before the wiring).
- **M5 rung type = MirrorChapter (ruling #4)**, now bound to a world,
  8-race flash-card blocks + youth-arc eps (Gate3's measured protocol),
  re-imprint = REBIRTH (WorldCampaign.budGeneration keys the chapter
  record). W1 content via script/ContentBuilder.buildM5; bar 115 measured
  on the 1J pair only. Product-path reader emergence (test/MirrorChapterSim,
  bud -> rookie rung -> flash cards -> exam, <=4 rebirth re-imprints):
  3 readers / 27 draws (11%; 3/18 = 17% on the 0x61B0 seed family, 0/9 on
  0x51A0) — inside finding #14's 8-25%/walk; 3 of 6 slots found a reader
  within 4 imprints. Readers: L/R 113/115, 100/102, 101/100. Control:
  Gate3 test_g3exam_reader reproduces 95_004 exactly on the split engine
  (102/102, frozen tri 878, final 973). Regression pins a sim reader
  (test/fixtures/m5-reader.json -> test/M5Chapter.t.sol).
- **Fees are USDC -> Treasury (owner 2026-09-27)**: hatch 3e6, starter
  3e6, bud 1e6 (WorldCampaign + GhostChallenge), breed 2e6 — 6 decimals.
  src/Treasury.sol: permissionless crank() into a SET-ONCE sink
  (src/TransmuterSenioritySink.sol: equal-split SENIOR on every listed
  tranche asset — Transmuter has no untranched entry point), permissionless
  harvestYield() into a weekly pot split by the Monday (UTC) daily
  finishers (one entry per bud carId per week; pull-claim; dust + empty
  weeks carry). NOT changed: contracts/qracing/MintClaim.sol (main-repo
  bridge, still a CDT mint fee).
- **Rake only to creators (owner 2026-09-27)**: creatorless half untaken;
  WagerEscrow lost revDistributor.
- **8-pet venues + co-op farm registered** (rulings #7/#8/#10) via
  script/ContentBuilder.sol from RegisterWorlds.s.sol; venue presets are
  write-once WagerEscrow.registerVenue (PAIRMERGE maxTicks 60).
- **PENDING -> mostly DONE (2026-09-27, owner unblocked)**: (b) WorldLoops
  Treasury hook (set-once setTreasury; recordDailyFinisher on an achieved
  daily) + EVENT_COUNT dailies scored by WorldCampaign.eventTally (W6 Farm
  may now registerDaily) — test/WorldLoops.t.sol +4; (c) WagerEscrow.t.sol
  creators-only expectations — green. STILL PENDING (a) deploy-script
  wiring, held for the engine-split lane (see runbook).
- **Chunked tournament settlement + refund timeline (2026-09-27)**:
  WagerEscrow.crankTournament(id, maxTicks) (permissionless; Locked ->
  beginRace -> Racing -> stepRace chunks -> finishRace + pay) against the
  IResumableRace spec in WagerEscrow.sol — the ENGINE DOES NOT IMPLEMENT IT
  YET (Sim is memory-only inside runRace); tested vs a mock wrapping the real
  engine (test/WagerEscrowChunked.t.sol: same winner + payouts as single-tx
  settle). Refund timeline: creator sets refundAfter at create ([1d, 90d],
  default 7d); refundTournament is permissionless after it for any
  Open/Locked/Racing pot. Heat alternative measured: 4-NN-car heat settle
  13.1M / 13.5M / 8.5M (GOOWEAVE/BOOSTGLIDE/PAIRMERGE) vs 30.2/34.7/19.4M
  for the 8-car race.

- **Community campaign + Inverted Ghost as a world toggle (2026-09-27)**
  (owner direction: "IG challenges should just be a toggle for worlds").
  Design memo: research/inverted-ghost.md.
  - WorldRegistry gained ADDITIVE open (trial-only) worlds and entry
    (curriculum) worlds that inherit the open world's trial.
  - src/CommunityCampaign.sol is the registry's play consumer. It reuses
    the WorldCampaign mechanics through the new src/CampaignLib.sol.
  - src/InvertedGhost.sol holds the GhostSpec. TIME_BAR and BRAIN are
    live; SCRIPTED is approved but waits on the engine.
  - It also holds the pot, funded by CDT/BYTES bud fees net of the
    poster's owner fee (no cap), with no deadline and a per-IG scored-
    attempt cap. First to certify wins.
  - Two leaderboard filters: fewest races per certifying bud, and fewest
    cumulative races per entry.
  - TIME_BAR bars: pick them with the calibration sim
    (test/CalibrateTrialSim.t.sol); the on-chain sanity band is
    CampaignLib.barSane.
  - src/CommunityLoops.sol: fee-funded dailies for normal community
    worlds. They never mint.
  - Community budding is free (no faucet). Any faucet later wired to
    community worlds must bring its own sybil gate.
  - Pending (other lanes): migrate WorldCampaign onto CampaignLib, and add
    deploy-script wiring (see the runbook section).
  - UI queue:
    - Show an entry world as "curriculum by X vs Y's ghost".
    - Show the pot, the fee asset and amount, and the owner-fee %.
    - Show both leaderboard filters.
    - Show the world's daily pool and today's budget.
    - Show the leaderboard (first to fell, fewest races).
    - Show the copied-entry flag.

## EIP-170 split + rules modules (2026-09-27, engine lane)

- **QRaceEngine was 59,742 B runtime (EIP-170 limit 24,576): undeployable
  on mainnet.** It is now split by role. The design memo is
  research/rules-modules.md.
  - BrainStore: the permanent brains, plus the linked BrainLearner (the TD
    pass, run in the store's own storage).
  - Versioned rules modules: v1 = QRulesV1 + QRulesV1Duel. They are
    STATICCALLed once per race with the race state as a raw memory image.
  - QRaceRunner: orchestration.
  - QRaceEngine: auth, the permissionless rules registry, per-car rules
    binding, LastRace, and every old selector (brain views/ops are
    forwarded verbatim).
  - Largest runtime is QRulesV1 at 23,524 B. Engine initcode is 31,382 B.
- **Byte-exactness.** All 8 DemoParity dumps are byte-identical to the
  pre-split Solidity (`cmp` of test/parity/out/*.jsonl), and
  `node test/demo-parity.js` is 8/8 byte-exact.
- **Other checks.** All 34 pre-split selectors and the RaceReplay topic
  are unchanged. On the snapshot tree (HEAD-equivalent tests) the default
  suite passed 336/336: 326 existing + 10 new in test/RulesModules.t.sol.
- **Gas vs pre-split, same seeds:**

  | Test | Change |
  | --- | ---: |
  | test_pbp_positions_valid | +0.9% |
  | test_game_flow | −2.1% |
  | test_learning_improves_finish | −2.3% |
  | TrackCeiling max-cells | −1.4% |
  | Whole matched suite | +0.45% |

  Outliers:
  - DuelGame.t.sol bars (the duelOnce measurement harness): +46–116%.
    Each duelOnce now reads both duel brains whole from the BrainStore
    and commits them back. This is not on the race path.
  - Small ReplayMode tests: +9–12%. They deploy the engine inside the test
    body, and the constructor now also creates the BrainStore.
- **Owner-directed additions in the same lane:**
  - Permissionless rules registry with a per-car version binding and a
    write gate. Invariant test: `test_other_version_never_writes_a_v1_pet`.
  - Data-described action heads: `registerKind`, `promoteHeads`.
  - SCRIPTED brain kind (255): `registerScriptedCar`, `validateScript`,
    and a per-round duel stream after 0xFF. These are the interface for
    InvertedGhost's SCRIPTED kind.
  - Resumable races (beginRace / stepRace / finishRace = IResumableRace).
    Bit-identical to runRace at chunk sizes 1, 7 and all
    (test/ResumableRace.t.sol). Non-training races only. An 8-NN GOOWEAVE
    race costs 31.9M one-shot; in 20-tick chunks the largest call is 11.2M
    (5 steps).
- **Follow-ups** (see the runbook section "EIP-170 contract size + rules
  modules"):
  - ~~World pinning of rules versions in WorldCampaign/WorldRegistry.~~
    DONE 2026-09-28 (rules-modules.md §7.1).
  - ~~Learner width generalization before the mainnet BrainStore
    deploys.~~ DONE 2026-09-28 (rules-modules.md §4a).

## 2026-09-28 deploy + rules-pin + rulings lane

- Deploy scripts compile again and share ONE routine
  (script/DeployStack.sol). DeployMainnet simulated AND broadcast to anvil
  with EIP-170 enforced (default code-size limit, 30M blocks) using stub CDT
  (18 dec) + stub USDC (6 dec); RegisterWorlds + RegisterStarters ran after
  it. Deploy.s.sol via the run.sh flow (+ a hatch smoke: 3 USDC landed in
  the Treasury). run.sh now passes `--slow` (one batched unlocked broadcast
  dropped a tx once, leaving a nonce gap).
- Rules pinned per world (ModeSpec.rulesVersion) through WorldRegistry,
  WorldCampaign, MirrorChapter, WorldLoops, CommunityCampaign,
  CommunityLoops, InvertedGhost, WagerEscrow; engine.beginRaceRules.
- BrainStore: setLearner(version) / setKindOps(kind) / ext storage.
- SCRIPTED IG ghosts live. Owner rulings A-E (scored-attempt cap removed,
  GhostChallenge retired, bracket tournaments, cranker tips, dailies at
  creation + IG phase switch) — see campaign-launch-runbook.md.
- via_ir trap seen twice this lane: a large TEST contract (IG suite) fails
  with "Yul exception: Could not create stack layout after 1000 iterations"
  even when every function compiles in a smaller contract, and a trivial
  helper call can tip it over. Fix = split the test contract (the IG suite is
  now 4 contracts + test/IGPhase.t.sol + test/IGScripted.t.sol).

## 2026-09-28 WORLDS UI lane (ui/campaign.js, demo/net-campaign.js)

- New WORLDS tab + Arena brackets, one UI in both builds. The demo mirrors
  every surface on ENGINE.chain (demo/net-campaign.js, content snapshot
  demo/campaign-data.js from scripts/dump-demo-campaign.js); nothing is
  on-chain-only. Playwright-verified end to end in the demo and on a fresh
  run.sh anvil deploy, zero console errors.
  - Phase 1: USDC fees (hatch 3, Genesis starter 3 with a 3-line picker,
    bud 1, breed 2): approve-then-call, cost + allowance lines, a MockUSDC
    "+100 test USDC" dev faucet, and the Treasury Monday pot with claims.
  - Phase 2: the campaign as a Super Mario Galaxy map. W1 to W6 are
    planets around the Observatory hub. Rungs are a planet trail to the boss
    (Trial) planet. Certification is a Power Star moment. Buds orbit their
    world. The lineage is a constellation. M5 is a comet. Screenshots are in
    docs/img/campaign-*.png.
  - Phase 3: community worlds (normal or open, dailies terms at creation,
    fund pot, bud/train/trial, claim daily, owner fee).
  - Phase 4: Inverted Ghost. Post TIME_BAR / BRAIN / SCRIPTED, with a
    move-script editor. The preview comes from engine.validateScript on
    chain (ENGINE.chain in the demo) and shows the path overlay. Also: entry
    curricula with their own dailies, the pot, both leaderboards and claims.
  - Phase 5: WagerEscrow brackets (create 2 to 8 entrants with stake, tip
    bps and refund window; enter; bracket view; permissionless settle that
    earns the tip; refund; cancel). An anvil/demo dev helper fills seats with
    bots on the other local accounts, fielding the Genesis founder brains.
- Seams for in-flight contract lanes (swapped at the 2026-09-28 merge, see
  "Merge: learners + dailies v2" below — no fallbacks remain):
  - `submitEntryWorld`: registerEntryWorldFull (0x65c186d7, with the v2
    DailiesTerms).
  - `postGhostChallenge`: postChallenge (0x6fa3bdf8, GhostSpec.multipleBps).
  - The ghost-trial win rule is READ from CommunityCampaign.GHOST_WINS_NEEDED
    (8/8 since 3d52fc3a). The demo mirrors 8/8 + GHOST_NO_CONTACT_TILES 255.
- Known gap: WagerEscrow.Content has no carry or tile-class fields, so
  brackets can't race W5 (carry) or W6 (plots). The picker offers only
  FINISH_ORDER content: W1 to W4 tracks and community worlds.

## World + community dailies v2 (2026-09-28, owner-approved goal)

The problem: world dailies (WorldLoops) and community dailies
(CommunityLoops) raced ONE of the world's own, already-trained rung tracks,
SOLO, and paid for simply finishing (or for >= 1 event). The PocketGP shared
daily was the model: a fresh on-chain maze each day, raced head-to-head
against a ghost, with a double payout for beating it. That model is now built
for every world.

**Daily maze per world, in the world's style.**
- `src/DailyMazeSpec.sol` defines `DailyMazeSpec`: size (7..13), junction
  density (openPct 25..60), goo (anywhere or beside the line only), boosts,
  and the world's own class tiles (crates, hurdles, items + deposits, plots,
  and one reserved inert class). `DailyMazeLib.validate` is the one gate for
  both registration surfaces.
  - Items and deposits come as a pair and need `carryEnabled`.
  - An EVENT_COUNT world must be able to score: a deliver world needs items,
    a harvest world needs plots, a smash world needs crates.
  - A community world may place only classes it DECLARED in its ModeSpec. A
    campaign world may also use the always-live crate and hurdle rows (W3 and
    W4 predate declared classes).
- `src/WorldMazeGen.sol` reuses MazeGen's carve, braid, open-up, starts and
  finish passes verbatim. Their visibility changed from private to internal
  and nothing else changed, so the PocketGP daily is byte-identical
  (`test/DailyMazeGolden.t.sol` pins digests captured before the change).
  Placement then works along the DRIVING LINE (the shortest path from the
  better of the two race starts):
  - Items, deposits, crates and hurdles are spread evenly along the line,
    at least 3 cells apart, in the order item, deposit, crate, hurdle. So
    every deposit has an item before it on the line.
  - Crates go on straight runs. Hurdles go on straight 1-wide corridors with
    road on both ends of the jump.
  - Boosts use the MazeGen straight-run rule and stay clear of barriers.
  - Plots and reserved tiles go BESIDE the line. Venturi goo is off-line
    only.
- Admissibility (`ClassMaze.analyze`):
  - `solvable` is addTrack's own BFS (crates passable, hurdles crossed by
    jump edges). It runs BEFORE addTrack, so a bad candidate is skipped
    instead of reverting the roll.
  - Aliasing uses the engine-exact hash (crates and hurdles observe as
    walls) and optimal-ACTION sets (4 moves plus a jump bit per direction).
    On plain mazes it equals Learnability.aliasPct (pinned).
  - The O(m²) pair scan was replaced by an O(m) grouped scan (pinned
    equal). It was the dominant cost: 1.5M instead of 2.3M per 13x13
    candidate, and Learnability's scan costs 3.3-4.1M on the same maze.
- `src/WorldDailyMaze.sol` rolls the maze. It keeps the best of 6 seeds,
  stopping at alias <= 25. The seed is `keccak("maze-runners-world-daily",
  space, worldId, day, attempt)`, with space 1 = campaign and 2 = community.
  - The maze is stored once per (roller, world, day), so the first caller
    pays the gas.
  - If no candidate is valid, the day is stored as FAILED and the loops fall
    back to the legacy rung. A bad spec can never brick a daily.
  - Rollers are owner-approved (WorldLoops and CommunityLoops). Players roll
    permissionlessly through `rollDaily` or through the first `claimDaily`
    of the day.
  - One generator serves every world family, because the family is data. It
    is 11,856 B, so no per-family contract is needed.

**Ghost + race** (`src/DailyRaceLib.sol`).
- The race is head-to-head with contact ON (legacy contention) and D17 Lane
  Blotto. The bud runs at eps 4 and the ghost at eps 3 (PocketGP's daily
  ghost base; worlds have no weather).
- noLearnMask 3 freezes both duel brains. The ghost is shared, so player B
  faces the same ghost as player A. A retry replays the identical race
  (block-stable seed, frozen brains), so only training the bud changes the
  result.
- Campaign ghost: `registerDailyGhost(world, carId, enabled)`. If none is
  registered, the daily races the registered wager ghost. Mode worlds are
  allowed, because a daily is not a wager. With no ghost, the daily is the
  legacy solo race with a byte-identical cfg.
- Community ghost: `DailiesTerms.ghostKind`:
  - NONE.
  - WORLD (IG ENTRY worlds only, since dailies belong to the entries after
    the per-entry ruling): the entry's open world's posted BRAIN ghost. A
    TIME_BAR or SCRIPTED IG has no car, so the daily runs solo.
  - BRAIN: a frozen exact clone of one of the creator's community buds,
    taken ONCE via `CommunityLoops.snapshotDailyGhost` (creator-only,
    set-once, bound to the world's rules pin). Until it is taken, the daily
    runs solo.
- SCRIPTED is rejected for dailies. Scripts are track-specific, and the only
  way to have one would be a per-day generated BFS script. Measured in
  inverted-ghost.md §10, a time-optimal script is UNBEATABLE without contact
  (2 wins in 1,600 races). With contact, which dailies use, it is a
  start-cell duel coin (~54% for every finishing arm). A slowed script is
  just a time bar, which is what the base tier already is.

**Tiers.**
- Base tier: finish (racing) or >= 1 tallied event (EVENT_COUNT).
- Ghost tier:
  - FINISH_ORDER: finish AND rank 0 (two DNFs pay nothing, pinned).
  - ELIMINATION: rank 0.
  - EVENT_COUNT: STRICTLY more events than the ghost, from per-car tallies.
- The ghost tier INCLUDES the base: claiming it after the base pays only
  the difference. Each tier is paid once per wallet per world (per dailies
  world, for community worlds) per day.
- ~~Campaign dailies mint `dailyReward` for the base tier and
  `GHOST_TIER_MULT` = 2x in total for the ghost tier.~~ SUPERSEDED
  2026-09-29: campaign dailies are solo + a BYTES ghost wager ("Daily ghost
  wager" below).
- Community dailies pay from the pot. The ghost tier is the base formula
  (slice AND claimCap) x `ghostMultBps` (10_001..30_000), minus what was
  already paid today, capped at the day budget. Nothing is minted (pinned by
  totalSupply).

**Numbers** (`test/WorldDaily.t.sol`, 30 days per preset, `script/DailySpecs.sol`):

| preset | valid days | alias <= 25 | mean alias | roll gas mean / max |
|---|---|---|---|---|
| W1 movement 11x11 (= PocketGP shape) | 30/30 | 30/30 | 5.7% | 2.92M / 6.37M |
| W2 venturi 13x13, goo off-line, 4 boosts | 30/30 | 30/30 | 9.4% | 5.16M / 9.22M |
| W3 jumping, 2 hurdles, open 30 | 30/30 | 25/30 | 16.5% | 5.63M / 9.99M |
| W4 shooting, 3 crates | 30/30 | 30/30 | 7.2% | 3.72M / 10.35M |
| W5 delivery, 2 items + 2 deposits, 60 ticks | 30/30 | 30/30 | 5.5% | 2.92M / 6.35M |
| W6 farm, 5 plots, 40 ticks | 30/30 | 30/30 | 5.7% | 3.10M / 6.91M |
| bound: 13x13 open 25, 3 crates + 3 hurdles + 8 plots | 5/30 (25 fall back) | 1/30 | — | 7.21M / 10.27M |
| bound: 13x13 open 25, all 6 attempts | 30/30 | 30/30 | 11.0% | 7.18M / 13.35M |

- A 15x15 worst case measured 21.3M, which is why MAX_DIM is 13 and the
  openness floor is 25. Every roll is under the 15M target.
- Daily claim, head-to-head, maze already rolled: 3.36M gas.
  - The first claim of the day, including the roll: 6.16M.
  - Both cars DNF (100 ticks, the worst case): 5.53M.
  - Delivery, 60 ticks: 4.65M.
- Runtime sizes:

  | contract | runtime size |
  |---|---|
  | WorldLoops | 16,735 |
  | CommunityLoops | 15,045 |
  | WorldRegistry | 19,565 |
  | WorldDailyMaze | 11,856 |
  | DailyMaze | 7,447 (unchanged) |

  All are under 24,576. PocketGP is 23,958; this lane did not touch it.

**Tests** (31 new):
- DailyMazeGolden: 2.
- WorldDaily: 10 (determinism, per-style validity, gas, bounds, both
  aliasing equivalences).
- WorldDailyLoops: 11 (maze, not rung; ghost tier 2x once; base then
  difference; two DNFs; wager-ghost default; new maze per day; validation;
  delivery more/no events; farm comparison; legacy rung).
- CommunityDailyV2: 7 (terms validation; BRAIN snapshot + tiers from the
  pot + supply; WORLD = IG BRAIN ghost; TIME_BAR solo; rolled maze;
  deployer set-once).
- DeployDailies: 1 (DeployStack wiring + all six presets on the real
  worlds).

Regressions green: WorldLoops 17/17, CommunityLoops, CommunityCampaign,
IGPhase, IGScripted, InvertedGhost, RulesPinning, WorldRegistry(+Mode),
FarmWorld, Features, DemoParity, RegisterWorlds, DailySeed, WorldCampaign,
Workshop(+Gate), MultiPet, Session.

**Owner flags.**
1. DIFFICULTY IS UNCALIBRATED. The dailies are now harder by construction,
   but no sim has run certified campaign buds against 30 days of style mazes.
   Buds are raised on narrow rung families (ladders, venturi rings, W5/W6
   corridors), and an open 11x11 maze is a transfer test.
   - Measured only: a bud raised ON today's maze finishes it (160 races).
   - A 480-race bud on the same maze did NOT finish it.
   - Recommendation: run a calibration sim of daily finish rate and
     ghost-beat rate per world before setting the reward numbers. The ghost
     should be a certified bud of the world.
2. ~~CONTACT ON (as asked) means the duels are coins. `breedBrains` never
   copies duel brains, so buds and ghost clones duel with BLANK brains~~
   RESOLVED by the learners merge (2026-09-28): buds and clones inherit DUEL
   brains (`BrainStore._inheritDuel`, inverted-ghost.md §10 flag b), so a
   DG_BRAIN snapshot / IG BRAIN ghost carries its trained duel brains into
   the contact-on daily and duels reflect trained skill, not coins. The
   duel still adds variance (and both duel brains are frozen, noLearnMask 3);
   switching dailies to no-contact stays a one-line change in DailyRaceLib
   (`noContactTiles` = 255) if the owner wants a pure time race.
3. SHARED CONTENT IS CONTESTED. Items and plots are shared overlays, so a
   delivery daily is a race for the items (trained bud 2 vs blank ghost 0,
   and vice versa). On the team-scored farm, a blank bud harvested plots
   the ghost had tended: base tier with 2 harvests vs the ghost's 1 in one
   pinned combination.
4. SAME-DAY MEMORIZATION (community only). A player can copy today's maze
   into a private world as a rung, certify there (on their own bar), and
   `budFromBud` into the target world. Campaign rungs are owner-fixed, so
   campaign worlds are immune. The payoff is bounded per wallet per day to
   the ghost tier (pot-paid, with claimCap scaled).
5. Community maze spec is OPTIONAL (w == 0 keeps the easy rung daily).
   Should it be mandatory for new worlds with dailies? Campaign mazes need
   the RegisterWorlds `WORLD_LOOPS` step or `registerDailyMaze`, and are
   owner-mutable from the next unrolled day (community terms are
   immutable).
6. W5 and W6 have no wager ghost (ModeGhostUnsupported). Their daily runs
   solo until `registerDailyGhost` is called with a certified mode ghost.
7. The DG_BRAIN source is a creator COMMUNITY bud only. IG also accepts pets
   and campaign buds; CommunityLoops has no PetNFT link.
8. The tick budgets for EVENT_COUNT dailies (W5 60, W6 40) are unmeasured
   guesses sized to the maze.

## Merge: learners + dailies v2 into the WORLDS UI lane (2026-09-28)

Branches `worktree-agent-ab996e7e2a901d377` (permissionless learners,
TDLearner, per-entry dailies, duel-brain inheritance) and
`worktree-agent-a4f03d0cc16386037` (dailies v2) merged, in that order, onto
the WORLDS UI + multiple-of-best-time lane (merge commits, no rebase).

**Conflicts and how they were resolved.**
- The learners merge applied cleanly. InvertedGhost, CommunityCampaign and
  CampaignLib auto-merged: the multiple-of-best-time trial (`ghostTrialOf`,
  `barTicks`) and the per-entry phase switch (`onBud` returns false after a
  win: the entry's own dailies terms, or free) coexist.
- `WorldRegistry`: ONE `DailiesTerms` struct carries both lanes (the v1
  payout fields + `maze`, `ghostKind`, `ghostMultBps`). `_setDailies` runs
  `_checkDailyRace` for every surface, including `registerEntryWorldFull`.
  `dailiesWorld(w) == w` (per-entry). SEMANTIC FIX: `DG_WORLD` used to
  require an OPEN world, but open worlds can no longer hold dailies
  (`registerOpenWorldFull` takes disabled terms only), so it now requires an
  ENTRY world (`parentWorld != 0`).
- `CommunityLoops`: the tiered claim (ghost tier / base tier, `dailyPaid`)
  from dailies v2, per dailies world = per entry. `dailyGhostOf` for
  `DG_WORLD` resolves the entry's PARENT and reads the IG through
  `ghostTrialOf` (the main lane replaced `ghostOf` in the hook interface).
- `test/CommunityDailyV2.t.sol`: the IG-ghost daily now registers the entry
  with its own terms (`registerEntryWorldFull(..., DG_WORLD)`) and is paid
  from the ENTRY's pot; an open world with enabled terms must revert.
- Docs: the dailies branch's flag "contact-on duels are blank-brain coins"
  is resolved by the learners merge (clones and buds inherit duel brains);
  struck through in this file, the runbook and inverted-ghost.md §9.1.

**Verified after the merge.** Default suite 461/461 (6 sparse groups; +1
is `WorldMazeParityTest`), DemoParity 8/8 scenarios byte-exact plus the
new world-maze check (72 WorldMazeGen / ClassMaze candidates byte-exact in
the demo's JS port), sims compile, sizes, DeployMainnet simulate + anvil
broadcast (EIP-170 on) with RegisterWorlds + RegisterStarters.

**UI sync (both builds).** The daily card shows today's generated maze
(the rolled track on chain, else a byte-exact preview from
`ENGINE.worldMaze`), the head-to-head ghost and both tier payouts, for
campaign worlds (WorldLoops, space 1) and community worlds / IG entries
(CommunityLoops, space 2); creators of DG_BRAIN worlds snapshot their ghost
from the card. The create-world and submit-entry forms carry the v2 terms
(maze style with a live sample, ghost kind, ghost tier ×). The IG posting
form takes the multiple of the best time (TIME_BAR: `optimalTicks`,
SCRIPTED: the previewed script's ticks) and shows the barSane band only for
untimed ghosts; timed trials are 8 solo races within
`ceil(best × multiple)`. The demo mirrors all of it on ENGINE.chain.

## Daily ghost wager + duel row drop (2026-09-29, owner rulings)

> **SUPERSEDED IN PART 2026-10-03** ("ghost wagers: double-or-nothing, one
> model" at the end of this file): a win now mints 2 x stake (no + reward),
> the stake cap is exactly the daily reward, the double budget and
> `setWagerTerms` are gone, an aged-out target FORFEITS (no re-arm), and the
> trial-track wager follows the same model. The economics below are history.

**Ruling 1: campaign dailies are two separate things** (`src/WorldLoops.sol`).
- SOLO daily, `claimDaily(world, slot)`: the day's shared, owner-free,
  block-stable maze (unchanged seed `keccak("WL.daily", world, day, track)`),
  raced SOLO. The objective (finish, or >= 1 tallied event on a mode world)
  mints `dailyReward` once per wallet per world per day. The old "ghost tier =
  2x reward" path is gone (`GHOST_TIER_MULT`, `dailyGhostClaimed`,
  `DailyGhostRun` removed from WorldLoops; CommunityLoops keeps its own).
- GHOST WAGER, a BYTES bet on the same maze vs the world's daily ghost
  (`dailyGhostOf`: `registerDailyGhost`, else the trial-track wager ghost):
  - `commitDailyWager(world, slot, stake)` burns the stake, uses the day's ONE
    attempt on that world (`dailyWagered[day][world][wallet]`, spent even on a
    loss), snapshots the day's track + tick budget + ghost + `dailyReward`,
    exact-clones the bud (movement NN weights AND duel brains) into the
    frozen car `keccak("WL.dwager", wallet, rulesVersion)`, and fixes
    `targetBlock = block.number + 4`. One pending daily wager per wallet.
  - `settleDailyWager(player)` is PERMISSIONLESS (no reveal): seed
    `keccak(blockhash(target), player, world, day)`. Target not mined yet:
    `SeedNotReady`. Target older than 256 blocks (`blockhash == 0`): RE-ARMED
    to `block.number + 4` (never voided, never raced on a zero hash, no
    refund). The race is DailyRaceLib head-to-head (contact on, Lane Blotto,
    eps 4 vs 3, `noLearnMask 3`, training off) and the win is the daily ghost
    criterion (finish ahead; ELIMINATION rank 0; EVENT_COUNT strictly more
    events).
  - WIN mints `stake + double + dailyReward` (double = `stake`, budget
    permitting, see caps). LOSS mints nothing: the burned stake is a BYTES
    sink.
- Pre-simulation: the daily race itself is deterministic and public, but the
  wager's seed needs a block hash that does not exist at commit, and the
  raced brain is frozen at commit. `test_seed_depends_on_future_blockhash`
  runs one committed even matchup (the bud vs its own clone) under different
  pinned target hashes: the seed moves every time and both a win and a loss
  occur.
- FREEZE (verified): a CERTIFIED bud cannot train (`BudIsCertified`), but any
  bud can be REBORN mid-flight (`WorldCampaign._bud` overwrites the slot's
  brain), and the daily does not require certification. So certification is
  not a freeze. The commit-time clone is; `test_pending_brain_frozen`
  retrains and then rebirths the bud during a pending wager: the clone's NN
  words and duel rows are unchanged, the settle still wins with the frozen
  raised brain, and the settle writes nothing to the clone or the ghost
  (noLearnMask bits 0 and 1).
- The trial-track `challengeWorldGhost` / `settleWorldGhost` wager (decaying
  multiplier, reveal) is UNCHANGED and separate (FLAG: two wagers per world
  may be one too many; retiring the trial-track one is an owner call).

**Inflation caps (owner rulings 2026-09-29, both same-day updates).**
A skilled wallet nets +stake minted per win, and a certified bud may beat the
ghost well over half the time, so the double is capped twice:
1. PRIMARY: `stake <= wagerMaxStake(world) = dailyReward x stakeMultPct / 100`
   (default 100, so the max stake IS the world's normal daily payout;
   owner-tunable per world by `setWagerTerms` up to 500; never above
   `MAX_STAKE` = 500; floor 1). A world with `dailyReward == 0` has no wager.
2. SAFETY VALVE: a per-world, per-(commit-)day DOUBLE budget of
   `dailyReward x budgetMult` (default 100, code cap 1000). Each win's double
   is `min(stake, budget left)`, first-come at SETTLE time; after that a win
   pays the stake back + the reward only. `wagerBudgetLeft(world, day)` is
   the view.
3. Flow counters: `wagerBurnedTotal` (every committed stake) and
   `wagerMintedTotal` (every win payout). Net inflation = minted - burned.
   `wagerDoubleMinted[day][world]` is the budget ledger.
4. PocketGP's `_decayMult` (multiplier decays per attempt) is NOT used: with
   one attempt per wallet per world per day there is nothing to decay. The
   decay stays on the trial-track wager.

**Economics** (stake S <= R = dailyReward, win-rate p, one try a day):
- Wallet EV per wager (budget not binding) = p(2S + R) - S = S(2p - 1) + pR.
  At the cap S = R: R(3p - 1). Break-even p = 1/3; p = 1/2 nets +R/2; a
  p = 0.9 certified bud nets +1.7R per world per day, on top of the solo
  daily's R. So the wager at most roughly doubles a strong wallet's daily
  BYTES from a world (vs about 3x uncapped at S = MAX_STAKE = 500 with
  R = 40, which is why the cap is tied to R).
- Worst-case daily net mint per world with N winning wallets:
  N x R (rewards) + min(N x S, budget) doubles <= N x R + 100R. The reward
  part scales with wallets exactly like the solo daily does; the double
  part is hard-bounded by the budget. Each extra wallet needs its own bud
  (1 USDC) and a brain that actually wins.
- System-wide the wager is a SINK whenever the population's mean win-rate is
  below 1/3 at full stake: net = sum over wins of (S + R) - sum over losses
  of S.
- `test_double_budget_bounds_daily_net_mint`: 6 wallets on one world and day,
  4 winners (the raised NN brain) and 2 losers (blank), budget 1 x R = 40,
  stake 15. Doubles paid 15, 15, 10, 0, so the budget binds exactly. Burned
  90, minted 4 x 55 + 40 = 260. The counters reconcile with `totalSupply`, and
  the inflation above the rewards (minted - returned stakes - wins x R = 40)
  is <= the budget.
- FLAGGED defaults: stake cap 100% of R, budget 100 x R per world per day
  (it should rarely bind: 100 max-stake wins per world per day), code caps
  500% / 1000x, stake floor 1.

**Measured** (`test/WorldDailyWager.t.sol`, NN kind 2 on a 7x7 daily maze):
- `commitDailyWager` 4.35M gas (NN exact clone + the day's maze roll).
  `settleDailyWager` 5.06M (NN head-to-head, 7x7).
- NN bud raised on a copy of today's 7x7 maze vs a blank NN ghost: wins
  8/8 pinned target hashes at 80, 160, 320, 400 and 480 races, and 0/8 at 240
  (it also DNFs the solo daily there).
- NN FINISHING IS FRAGILE (FLAG, bears on difficulty calibration):
  - The identical bud raised by a different wallet address never finished
    the same 7x7 maze in 480 races. Training seeds mix in the runner.
  - A kind-2 NN bud never finished the 11x11 W1 movement daily in 320
    races on a copy of that maze.
  - The shipped 11x11 daily presets may be far out of reach for NN buds.
    Calibrate before setting rewards (DEV-NOTES dailies-v2 flag 1).

**Tests** (+13 new, 3 rewritten):
- `WorldDailyWager`, 12 tests:
  - win pays 2S + R (mint);
  - loss burns (supply -S);
  - one attempt per world per day, one pending per wallet;
  - commit guards;
  - the seed moves with the future blockhash (win and loss both occur);
  - re-arm;
  - permissionless settle pays the player;
  - pending freeze;
  - ghost and reward are snapshotted;
  - EVENT_COUNT delivery scoring;
  - stake cap tied to R;
  - the double budget bounds net mint.
- `WorldDailyLoops`:
  - the ghost-tier tests became solo tests (solo ignores a registered
    ghost; DNF pays nothing; delivery and farm objectives);
  - 9 pass.

**Ruling 2: duel inheritance drops rows for young brains** (`BrainStore._inheritDuel`).
- Row r (RPS 0..3, Blotto 4..12) is KEPT with p = inheritPct/100:
  `pseudoRandom(mixSeed(seed ^ 0xD0E3, r), 100) < inheritPct`. This is the
  movement brain's rule with its own salt.
- A dropped row is written BLANK (0) and never mutated.
- It applies to every kind: duel brains are tabular even under NN, and NN
  movement weights still ignore inheritPct.
- inheritPct 100 (clones, buds, snapshots, the wager clone) is byte-exact
  as before.
- Mirrored in `demo/engine.js` `ENGINE.chain.breedBrains`.
- `test_breed_inherits_duel_brains` pins it: the exact kept/dropped set from
  the salt, a drop overwrites an old row, and an NN young bud drops too.
- DemoParity now also dumps the NN 40% child's duel rows.
- `node test/demo-parity.js`: "all 8 scenarios byte-exact" (+ 72 world-maze
  candidates).

**UI** (ui/campaign.js; demo mirror demo/net-campaign.js).
- The daily card is SOLO ("Daily reward", "Run solo daily").
- A separate "Ghost wager" panel shows:
  - the stake input with a live win/lose preview;
  - max stake (= the daily reward) and today's remaining double budget;
  - commit;
  - the pending state: burned stake, seed block vs the current block,
    "Mine & settle";
  - settle (retries on re-arm);
  - the result: won (stake back + double + reward) or lost (the burned
    amount), with the seed;
  - a replay button.
- The galaxy view has a "Daily ghost wager in flight" banner.
- The demo answers `eth_blockNumber` / `evm_mine` from its tx block counter
  and simulates `blockhash(n)` as `keccak("demo-blockhash", salt, n)` (0 once
  more than 256 blocks old).
- Playwright (Chromium) run: solo daily, commit (300 -> 275 BYTES), second
  commit refused `GhostPending`, pending panel, settle, loss with 25 burned,
  commit after settle refused `WagerUsed`, replay. Zero console errors.
- Screenshot: `docs/img/daily-ghost-wager.png`.

**Sizes** (runtime): WorldLoops 20,626 (was 16,735). BrainStore 23,446 (was
23,334). Both are under 24,576; BrainStore has 1,130 B of headroom left.

**Community dailies unchanged** (pot-funded base + ghost tiers). FLAG: the
owners may want the wager model there too, because a community ghost tier is
block-stable and so can be pre-simulated (inverted-ghost.md §9.2).

## Dailies difficulty + daily ghosts, NN (2026-09-29)

Memo: research/dailies-difficulty.md (pre-registered). Harness:
test/DailyDifficultySim.t.sol (sims). Answers flags 1, 3, 6 and 8 of the
dailies-v2 list above, on NN buds raised on the product path (Genesis line ->
starter -> bud -> curriculum -> Trial).
- Flag 1 (difficulty): the maze dailies are UNWINNABLE for certified NN pets
  (certified solo W1 4%, W2 0%, W6 14% ~ BLANK); no spec in bounds fixes it.
  A family-draw daily (a fresh draw of the world's own generator) passes every
  criterion on W1 (S 79 / G 34 / untrained 35 / 16). Recommended, not built.
  W2's venturi generator has only 6 outputs (FLAG).
- Flag 3 (shared content): W6 shared plots measured skill-preserving; W5
  shared items = race to the items -> per-car items recommended.
- Flag 6 (ghosts): certified NN ghosts shipped for W1, W2, W6
  (script/data/daily-ghosts.json, script/RegisterGhosts.s.sol,
  test/RegisterGhosts.t.sol). None for W3/W4/W5 (below).
- Flag 8 (EVENT_COUNT tick budgets): unchanged; the W6 sweep up to 100 ticks
  never separates certified from BLANK.
- NEW: no NN pet can certify W3/W4 (bud copies kind 2; no player promote);
  NN flag-7 decoder alias (plot/carry "work ahead" decodes as the next
  direction's WALL column) blocks W5 NN certification (0/7) — memo §1.5.
- NEW: W6 bar 20 passes untrained NN ladder buds frozen; re-measure on NN.

## NN sense fix, per-car items, W5/W6 bars, family dailies, W3 learner fix (2026-09-30)

Memo: research/dailies-difficulty.md §5 (pre-registered in §5.0).

Engine (rules v1 in place, all mirrored in demo/engine.js, DemoParity
byte-exact):
- Flag 7 decodes to Normal + WORK col 59+4d; the holding bit decodes to HOLD
  col 57. The Genesis W1/W2 digest is unchanged (test/SenseFix.t.sol).
- Per-car items under ACTOR credit.
- WORK DONE (an empty-handed car with an empty item layer finishes), with a
  matching chunked stop rule.
- Pickup hindsight credit, and the P1 wall stamp dropped for kinds 0-2 in
  EVENT_COUNT races.
- Delivery tie-break (first done wins).
- Kind-3 masked training: a frozen action trains the verb-sense rows. This is
  the W3 fix; the promote-time prior was measured insufficient.

Content and bars:
- W5 lane-ladder rungs + Trial, bar 14: certified 40/40, controls 0/40.
- W6 bar 32 (was 20, which passed untrained NN buds).
- W1-certified buds certify W3 8/9 and W4 9/9 through the gated curriculum
  (CampaignPathSim).

Dailies:
- The campaign presets are family draws (DailyMazeSpec w == 1, h = family;
  WorldFamilyGen) of each world's current generator.
- W1 / W2 / W3 / W5 / W6 pass the skill-gradient criteria.
- **W4 (crate flow) does not**: W1-driving buds drive it untrained.
- Certified NN ghosts for all six worlds (W3/W4 kind 3):
  script/data/daily-ghosts.json.

Sizes: QRulesV1 23,930 (646 B margin), BrainStore 23,510.

## Challenge dailies + creator daily options (2026-09-29)

Owner rulings, implemented; the design is in research/inverted-ghost.md §9.2.

**Contracts** (small, localized diffs):
- `WorldRegistry`:
  - `registerOpenWorldFull` now stores the open world's `DailiesTerms`, the
    CHALLENGE daily. They must have a maze, `budFee == 0` and `ownerFeeBps
    == 0`, and tile classes are validated against the open world's
    ModeSpec. `DG_WORLD` is allowed on an open world (its own IG ghost).
  - `DailiesTerms` gains 3 appended fields: `targetMultBps` (0 | 1.00–5.00×)
    and `lbShareBps` (1–5_000) + `lbTopN` (1–10), both or neither. Both
    options are refused on EVENT_COUNT worlds.
- `CommunityLoops`:
  - `claimChallengeDaily(open, entry, slot)`: a bud from any entry whose
    parent is `open`. `claimDaily` refactored into `_claim(dw, budWorld,
    slot)`; the race seed is `(dw, day, track)`, identical for normal worlds.
  - The time target is cached per (day, world): `dailyTargetOf`,
    `DailyTimed`.
  - The leaderboard add-on: `_openDay` carves the reserve out of the pot.
    The board keeps ≤ N distinct times with counts; `lbShareOf`,
    `claimLeaderboard`, `sweepLeaderboard` (after `LB_CLAIM_DAYS` = 7),
    `leaderboardOf`.
- `InvertedGhost`, `CommunityCampaign`, `DailyRaceLib`, `WorldLoops`: untouched.
- Campaign dailies (WorldLoops) get neither option.

**ABI change.** The `DailiesTerms` tuple grew, so the three `…Full`
registration selectors changed: `registerWorldFull` `9ad48fcb`,
`registerOpenWorldFull` `68d626ac`, `registerEntryWorldFull` `307b45fd`.
They are updated in ui/campaign.js and demo/net-campaign.js. Any script
building `DailiesTerms` with named-field struct literals must add the 3
fields; the tests assign fields one by one, so they compile unchanged.

**Sizes** (runtime): WorldRegistry 20,401 → 22,315; CommunityLoops 15,145
→ 22,225. That leaves about 2.2k of headroom each. CommunityLoops' growth is
mostly the inlined `CampaignLib.optimalTicks` BFS plus the leaderboard. If
another lane needs room, the first candidates are moving the leaderboard
into a library, or reading the target from an external `optimalTicks`
view.

**Flags.**
1. The challenge pot takes no bud-fee share (deposits only). The one-field
   extension is in §9.2.
2. The ghost tier ignores the time target.
3. EVENT_COUNT: no target or leaderboard (an "≥ k events" target is the
   follow-up).
4. The leaderboard's 50% cap on its share of the budget.
5. Unclaimed places return only at the sweep (7 days).
6. The challenge daily does not require the entry to be ENROLLED (any entry
   whose parent is the open world, copied entries included).
7. **Difficulty:** NN founder buds raised on an 11×11 Movement daily maze
   finished only 2 of 4 world-days in the tests. The tests use a 7×7
   sprint maze. This corroborates the "dailies v2" flag 1 (uncalibrated).

**UI (both builds).**
- The open world's card is the challenge daily: a bud picker over your buds
  in any of its entries, "Race the challenge daily", the time-target line
  and the leaderboard (today's board, reserve, yesterday's claim).
- The IG view has a "🏆 Challenge daily →" button.
- The create-world form (normal and open) and the entry form gain "Time
  target (× best time)" and "🏅 Leaderboard add-on" with share / top N and
  explanations. The open world's form hides the bud fee and owner share
  and requires a maze.
- The post-ghost modal summarizes the challenge daily (head-to-head only
  with a BRAIN ghost).
- The demo mirrors all of it (validation, `_openDay` carve, board, claim,
  sweep, `DailyTimed`).
- Playwright (demo): form → register → post → 2 entries → fund → race from
  entry B: achieved, 7 vs target 24 ticks, beat the ghost, +28 BYTES =
  384 × 5% × 1.5. Next day: claim place #1 of 3 = 16 / 3 = 5 BYTES. Zero
  console errors.

## Known flakes

- ~~WorldLoops.t.sol showed 6 blockhash/seed-timing-shaped failures once
  under a full parallel suite run (2026-09-05); passes standalone and
  on re-run. If it recurs, deflake by pinning roll targets per test.~~
  DEFLAKED 2026-09-27. No in-contract nondeterminism exists (WorldLoops/
  WorldCampaign/engine read no gasleft/prevrandao/timestamp-seed; every
  seed is explicit or commit-reveal), and the failure did not reproduce on
  forge 1.5.1 (5x standalone + in parallel runs, all green), so the fix removes
  every AMBIENT input the suite consumed rather than one proven trigger:
  (1) setUp pinned block/time only at its END — registration ran at the
  runner's default block/time; now pinned first (and re-pinned last);
  (2) every ghost test's seed was blockhash(targetBlock) as SYNTHESIZED by
  the executor backend for an unset hash (never a cheatcode-pinned value) —
  the only settle input the test did not own, and exactly the
  "blockhash/seed" shape of the failures; now `_mineSeed` rolls past the
  target and pins it with vm.setBlockhash; (3) roll targets / expected
  targetBlocks were computed from values read back off the moving block
  (tb from ghostCommitOf, block.number, block.timestamp + 1 days — the
  via_ir optimizer may CSE NUMBER/TIMESTAMP reads across vm.roll/vm.warp);
  now every target is an absolute constant (GHOST_TB = T0_BLOCK + 4,
  asserted against the commit). No assertion was removed or weakened.

## How to use this file

Append under the dated section headers above; keep provenance (owner
ruling vs suggestion vs measured finding) on every line. When an item
ships, strike it here with a pointer to the commit/spec.

## 2026-09-30 — probe-gated curriculum, W1 flow family, W2/W3/W4 (campaign-trials.md)

- ON CHAIN (WorldCampaign + external CurriculumLib): setCurriculum / probe /
  rungState / setTrialPool / setBrainSpec; rung locks, prerequisites,
  rehearsal 1-in-4, alpha 3,125 after the first graduation, pooled Trials,
  promotion to kind 3 with head-only masks, the TILE guard on every trial /
  pool track. Legacy (unconfigured) worlds byte-exact.
- W1 rebuilt on script/FlowTracks.sol (down/east flow junction tracks): the
  old ROOKIE / ladder / venturi rungs are mutually contradictory for a local
  observer (oracle local policy DNFs ROOKIE). WorldBuilder.legacyW1 keeps
  the retired tracks for the historical sims only.
- Engine twin (scratchpad qeng.c): byte-exact solo kind-2 race + TD pass;
  pinned by test/TwinParitySim.t.sol, test/WorldCampaignGate.t.sol (goldens
  computed by the twin) and test/CampaignPathSim.t.sol (log-for-log).
- UI (ui/campaign.js) + demo (demo/net-campaign.js mirror): rung lock /
  graduation badges, 🔬 Probe button + per-race result modal (from the
  Probe event's steps[]/bars[]), rehearsal note, "try the Trial" prompt,
  pooled-Trial wording. demo/campaign-data.js regenerated from a local
  deploy (scripts/dump-demo-campaign.js now dumps gates / pools).
- FLAGS: W2 memorizers ~15% are inherent (one-lesson family); W2 erases W1
  driving so W3/W4 branch from W1; DailyDifficultySim.t.sol does not compile
  on the merged tree (other lane).

## 2026-10-02 — multipliers justified, Trial lock, rung necessity, lineage retention (campaign-trials.md §9-§14)

- OWNER RULINGS 2026-10-02 #1-#4 + design-vs-implementation audit #2-#5, #12.
  Pre-registrations are committed before each run (§9.1-§9.6).
- MEASURED (twin, exact protocol): no probe/Trial multiple satisfies the
  pre-registered objective (memorizers <= 1% binds: 1.3% GOO-only generalists
  pass every probe + the Trial at every setting certifying >= 90%) -> the
  shipped 1.5x / 1.3x / 7-of-8 STAY, now justified as the frontier optimum.
  Finding: the NN driver never learns speed-2 lanes (fresh J1/J3 draws at
  1.33-1.5x optimal): any probe below 1.5x fails the junction rungs.
- ON CHAIN: Trial LOCK (TrialLocked), the stop rule (ProbeDue, 16 races
  between probes), lineage bitmask + setRetention + retain() + lineageOf,
  setSources, EVENT_COUNT gate (probe = events >= minimum; W5/W6 NOT armed:
  needs a measured minimum, content lane). PocketGP.resumeTraining refuses
  graduated NN pets. MirrorChapter refuses gated worlds (M5 retired,
  test/M5FlowSim.t.sol). prereqsOf removed (EIP-170).
- CONTENT (W1, my lane): W1 = TURNS, J3, GOO (rung-necessity ablation, §11;
  J1 tracks still built for id stability). Twin goldens in
  WorldCampaignGate regenerated (scratch cw/gatefix3.py).
- Armed in WorldBuilder._armSkills: W2 retention (priorEvery 4, 8 races),
  W3/W4 retention (3 races), W3/W4 sources = {W1}.
- FLAG: W1 -> W2 retention is 0-3% at every priorEvery with the current
  venturi content (and 0-3% with the aliased corner removed; interleaved
  training holds neither world) -> W2 is uncertifiable under the ruling until
  the content lane ships a flow-compatible W2. Re-run: cw/studyC.py 4 8.
- UI (ui/campaign.js) + demo mirror (demo/net-campaign.js): 🔒 Trial with
  the missing rungs / worlds, "keeps W1 ✓/⟳" chips + 🧭 Retain button and
  modal (Retain event steps/bars), "🔬 Probe due", allowed sources in the
  branch picker. demo/campaign-data.js regenerated from a local deploy.

## 2026-10-02 content lane: W2-W6 content, gates, ghosts (campaign-trials.md §16-§21)

**Worlds.**
- **W2 SPEED.** Replaces venturi with FlowTracks kinds 11-13: rungs BOOST
  (seed 18), then SLICK (seed 15). The Trial is 16 STRIAL draws, 6/8 within
  1.3x. W1 retention: 1 in 8, retain 8. The venturi rungs are still built
  (unregistered) for track-id stability.
- **W3 / W4 v2.** Must-use-verb families (kinds 14-21). The Trials grew to
  1,053 / 1,512 layouts (were 18 / 36).
- **W5 and W6.** Both are EVENT_COUNT gated. W5: `_gateW5`, min 2
  deliveries per race. W6: `ContentBuilder._gateFarm`, min 4 harvests.
  Neither has lineage retention (measured as infeasible).

**Dailies and ghosts.**
- Families 2/3/4 of the daily maze draw STRIAL / HTRIAL2 / CTRIAL2. The
  `demo/engine.js` mirror is `flowProgram2`.
- All six daily ghosts were re-picked on calibration days and confirmed on
  held-out days (`script/data/daily-ghosts.json`).

**Sizes.** `WorldFamilyGen.generate` is PUBLIC, i.e. a linked library like
CurriculumLib. Inlined, WorldDailyMaze was 26,843 B; it is now 12,197 B,
with the library at 15,518 B. The forge deploy and scripts link it
automatically. A manual mainnet deploy must deploy and link WorldFamilyGen
before WorldDailyMaze.

`demo/campaign-data.js` was regenerated from a private anvil deploy.

**Flags.** See campaign-trials.md §21. The headline items:
- W2 Trial-family transfer is 9/16 (east-side boost).
- W3 / W4 certification is 59-92% per line.
- The W4 Trial costs 25.4M gas. **Closed 2026-10-04** (campaign-trials.md §26.6: <= 19.1M).
- W5 / W6 run without retention, and W5's balanced line certifies 65%.
- Ghost band misses in W3, W4, W5 and W6.

## 2026-10-03 — ghost wagers: double-or-nothing, one model (research/wager-house-edge.md)

Owner rulings 2026-10-03 on both BYTES ghost wagers in `src/WorldLoops.sol`
(supersedes the payout, the caps and the re-arm of "Daily ghost wager"
above, and the trial-track wager's decay + reveal):

- **One model.** DAILY (`commitDailyWager` / `settleDailyWager`: the day's
  maze vs `dailyGhostOf`) and TRIAL-TRACK (`challengeWorldGhost(world,
  slot, stake)` / `settleWorldGhost(player)`: the world's trial track vs
  `worldGhost`, racing worlds only) share `_stakeBud` / `_commit` /
  `_settle`:
  - stake 1..`dailyReward[world]` (`wagerMaxStake` == the reward), BURNED at
    commit;
  - the bud is exact-cloned into a frozen car; ghost, track and tick budget
    are snapshotted; target = commit block + 4;
  - PERMISSIONLESS settle, seed `keccak(blockhash(target), player, world,
    day)` (trial-track: `..., "T"`); the race is DailyRaceLib for both (the
    trial-track wager now uses the world's `trialMaxTicks` and the daily's
    win criterion: finish ahead of the ghost);
  - one attempt per wallet per world per day per wager (`dailyWagered`,
    `ghostWagered`), one pending commit per wallet per wager.
- **Double-or-nothing.** A WIN mints `2 x stake` (the owner's `stake +
  dailyReward x stake / maxStake`, maxStake == dailyReward: a max-stake win
  pays 2x the daily reward in total). A LOSS mints nothing. Net BYTES per
  wager = `stake x (1 - 2p)`.
- **Removed:** the per-world double budget (`setWagerTerms`, `wagerTerms`,
  `wagerBudgetLeft`, `wagerDoubleMinted`), `MAX_STAKE` 500, the decaying
  multiplier (`ghostMultPct`, `ghostTriesToday`, `ghostPaidToday`), the
  trial-track reveal (`commitHash`, `BadReveal`), `cancelStaleCommit`,
  `ghostCommitOf` (read `ghostCommits(player)`: the same `Wager` tuple as
  `dailyWagers`), both Rearmed events. `wagerBurnedTotal` /
  `wagerMintedTotal` now count both wagers.
- **Aged-out target = FORFEIT (deviation from the ruling's "re-arm").** A
  settle more than 256 blocks after the seed block settles as a loss
  (`expired` in `DailyWagerSettled` / `WorldGhostSettled`, seed 0). PoC on
  the base contract: a player who saw a losing mined hash let it age out,
  and the re-arm's fresh seed turned the loss into a paid 120-BYTES win.
  Re-arm = a free reroll. Never raced on a zero hash, never refunded.

**The house-edge simulation** (research/wager-house-edge.md, held-out,
NN populations of all 3 Genesis lines, 1.12 M twin races, the twin
reproducing dailies-difficulty §6 exactly):
- The owner's rational certified bettors BURN on every world and both
  wagers: CERT win rate daily W1 24.5, W2 31.8, W3 47.9, W4 32.5, W5 28.9,
  W6 44.7%; trial W1 23.5, W2 12.3, W3 47.5, W4 35.5%. W3 and W6 are thin.
- A mixed everyone-bets population burns everywhere.
- The house LOSES to strategic bettors: a population of the best certified
  bud (daily W2, W3, W5, W6; trial W1 93.8%, W2 62.5%) and pre-simulating
  bettors who only commit when today's public matchup favors them (daily
  W1, W2, W3, W6; trial W1 79.8%). W2-certified brains budded back into W1
  win W1's trial-track wager 73%.
- On-chain parity: 72 / 72 fixture wagers through the real WorldLoops match
  the twin (the engine mixes car ids into its RNG: an exact replay must race
  the chain's car ids; the measured rates are id-insensitive).
- Re-runnable on re-picked ghosts: `scripts/wager-rates.js` ->
  `script/data/wager-rates.json` -> `scripts/wager-house-edge.py`;
  `test/WagerHouseEdgeSim.t.sol` (sims) gates A1 + on-chain twin parity.

**Flags:** forfeit vs re-arm; hide the race track until settle (measured to
close most of the daily leak); retire the trial-track wager (fixed track =
static per-bud odds) or give it a much stronger ghost; re-pick the W3 / W6
ghosts.

**Tests:** WorldDailyWager 12 (win = 2 x stake incl. max = 2x the daily;
aged-out forfeit, no reroll; stake cap = the reward; uncapped net flow),
WorldLoops trial-track wager rewritten (win / loss / permissionless seed
hardening / forfeit / one try a day incl. both wagers pending / stake
bounds), RulesPinning + RegisterGhosts adapted. **UI** (ui/campaign.js +
demo/net-campaign.js mirror): no budget, "win pays 2x stake (max = 2x the
daily)", one try a day for both, settle-within-256-blocks / forfeited
states, no reveal secret. No browser in this environment: the demo mirror
was exercised headless in node (commit, SeedNotReady, settle, a max-stake
win = 80, loss, one try a day for both wagers, stake > reward refused,
aged-out forfeit, no re-arm); ui/campaign.js is syntax-checked, not
clicked through. **Size:** WorldLoops 17,903 B runtime (was 21,540).

**Verified** (sparse groups, default profile): WorldDailyWager 12,
WorldLoops 16, RulesPinning 7, RegisterGhosts 2, WorldDaily +
WorldDailyLoops + DeployDailies 20, RegisterWorlds + WorldCampaignGate +
ChallengeDaily 22, IG* 12, Community* 19, DemoParity 9 + `node
test/demo-parity.js` (all 8 scenarios byte-exact; world maze 792
candidates byte-exact), `node test/demo-wager.js`; sims:
WagerHouseEdgeSim 2 (A1 gate, 72 / 72 on-chain parity).

## 2026-10-03 — verb-head learning lane (campaign-trials.md §22)

Pre-registered (§22, committed before every sweep), calibrated on PathSim
seeds 0-39, confirmed on held-out 300-339 and a fresh population 600-639.
- **Root cause (W3).** The masked JUMP step's TD target bootstraps off the
  FROZEN movement heads at the landing cell — a 2-cell relocation they never
  made, whose observation (hurdle behind, corridor ahead) aliases a W1 start
  cell (~45-60 whatever the truth). So J tied with the pre-hurdle movement
  values and greedy resolved the tie by noise. The frozen-margin quartiles
  predict certification 14 / 22 / 25 / 28 of 30.
- **Shipped (rules v1 in place, mirrored in demo/engine.js):**
  `QBrainLib.trainStepMLP9(..., ret)` — a masked-in JUMP step trains toward
  max(TD target, realised return); `QBrainLib.returnStep` accumulates the
  return in BrainLearner / TDLearner's reverse pass. Every other column,
  kinds 0-2 and 4: byte-exact.
- **Measured:** W3 87 / 100 / 95% on 600-639 (previous learner 74 / 74 /
  49% on the same seeds), 95 / 98 / 87% on 300-339 (was 68 / 75 / 59%);
  W1 driving replays byte-identically (108/108); W1/W2 twin logs identical;
  on chain 501/501 CampaignPathSim lines = the twin. W4 / W5 unchanged.
- **Retired after measurement:** lower bound on fire columns, Monte-Carlo
  verb targets, fire columns born as movement copies (they made shooting
  FREE: 25/30 untrained W4 buds certified through the gate), a bias toll on
  those copies (no W4 gain), frozen cone rows, W5 event-race lower bound and
  WORK-as-goal decoding.
- **Test:** test/VerbLearning.t.sol (fixture test/fixtures/verb-learning-nn.json)
  pins the twin's R0 outcomes on chain.
- **Flags (§22.12):** W3 line 0 87% on the fresh population (shape C: W1
  parents that cannot drive the R0 finish approach); W4's failures are
  "graduated, then failed 5 Trials" (gate/protocol); W5 balanced is a lesson
  coverage hole (L0/L1 lessons all-right, probe pools all have left work);
  OFF not 0 on 600-639 under ANY learner (zero-born verb vs negative frozen
  values); memorizers certify more (verb generalists).
- Twin tooling: scratch `vl/` (lib.js + `eng/var.js` knob engine,
  exp.js / classify.js / cross.js / cmpchain.js).

## 2026-10-03 lane w5w6-flow: W5 / W6 on the W1 flow convention (campaign-trials.md §23-§24)

- **W5.** FlowTracks DSLOW + DLANE lessons (kinds 22 / 23) — superseded
  2026-10-04 by DSLOW, DLANE, DTRIAL (the §23.2 rule's pick, §25) — pooled DTRIAL
  Trial (kind 24, >= 1 delivery in 6 of 8), probes >= 1 delivery. W1 sources,
  retention 1 in 8 + 8 retain draws.
- **W6.** FlowTracks FFIELD lesson "fe5" (kind 25), pooled FTRIAL Trial "ft6"
  (kind 26, >= 2 harvests in 6 of 8), probes >= 2 harvests; ripen 1,
  harvest 60, 44 ticks. W1 sources, retention armed.
- **Mechanism.** `WorldCampaign.setTrialPool` takes EVENT_COUNT worlds
  (`multBps` = the per-race minimum). WorldCampaign 24,125 B.
- **Engine.** HARVEST WORK DONE (`QRulesV1.fieldDone`): an EVENT_COUNT car
  that empties the field is done. Mirrored in demo/engine.js; DemoParity 8/8
  byte-exact + world maze.
- **Dailies.** WorldFamilyGen families 5 / 6 = FlowTracks DTRIAL / FTRIAL;
  DailySpecs ticks 44 / 44. The demo mirror (`workProgram`, `flowPaint`
  textures >= 20) matches the twin generator on 3,000 draws per kind, and
  FlowTracks.t.sol pins the Solidity generator to the twin
  (`test_twin_hashes_2026_10_03`).
- **UI / demo.** ui/campaign.js words EVENT_COUNT bars ("with >= 2
  harvests"); demo/net-campaign.js scores a pooled EVENT_COUNT Trial.
  demo/campaign-data.js regenerated from a private anvil deploy.
- **Chain.** CampaignPathSim W1 -> W5 / W6 (seed 700, every line) is
  log-identical to the twin. A graduating W5 DLANE probe costs up to 25.6M
  gas (over the 24M budget, under a 30M block).
- **Flags.** W6 certification 15-65% per line on held-out; W1 kept short of
  90% on both worlds; one W5 single-lesson driller certifies; the W5 probe
  gas; W5 / W6 daily ghosts must be re-picked; re-measure after the
  verb-learning lane's learner fix merges.

## 2026-10-03 — audit fixes: escrow fielding, NN breeding, dailies registration, runbooks

research/design-vs-implementation.md items 1, 7, 9 (registration), 15.

**Escrow fielding (item 1).** `src/FieldGate.sol` (no owner; immutable
PocketGP / PetLens / WorldCampaign / CommunityCampaign) resolves the `field`
argument of `WagerEscrow.propose / accept / enterTournament` against
msg.sender: the caller's OWN HEALTHY PetNFT pet (ref = tokenId; RETIRED grades
4, unrated 0, dud 1: all refused) or the caller's own campaign / community bud
(ref = source << 248 | world << 8 | slot). Everything else is refused
(`NotYours`, `NotRaceReady`, `NoBud`, `BadRef`). Selectors unchanged; the
proposer now freezes at propose (`_freeze` = resolve + clone). WagerEscrow is
deployed after CommunityCampaign. Exploit regressions
(test/WagerEscrowFielding.t.sol, real stack, NN starters and buds): 0/11 on the
pre-fix code (all 8 exploit tests "next call did not revert"), 11/11 on the
fix. Mechanics suites (WagerEscrow, WagerEscrowBracket, EightPetVenues,
RulesPinning) use the `test/OpenFieldGate.sol` double. UI: bracket entry
sends refs; the dev "fill with bots" helper onboards each bot with its own
Genesis starter + W1 bud (MockUSDC faucet) because founder lines are no longer
fieldable. Demo mirror + `node test/demo-fielding.js`.

**NN breeding (item 7).** Breeding.breed gives the foal the parents' kind
(`KindMismatch` before any fee otherwise). research/nn-breeding.md
(pre-registered, held-out 900-959): same-line foals certify W1 100 / 98.3 /
96.7%, cross-line 98.3 / 100 / 98.3% (H1, H2 PASS); on chain 12/12 foal-rooted
buds certify with 747/747 log lines equal to the twin. H3 FAIL (flag): foals
(and starters) are no cheaper to raise through W1 than a random NN.
test/BreedingNN.t.sol pins the contract's foal to the twin
(`scripts/nn-foal-fixture.js`). UI breed modal + demo mirror.

**Dailies (item 9).** `script/RegisterDailies.s.sol` (core
`script/DailiesSetup.sol`): mazes, NN daily ghosts, `registerDaily` (default
40 BYTES), trial-track wager ghosts on W1-W4. test/RegisterDailies.t.sol: the
real deploy + registration, then Genesis starter -> W1 bud -> gated curriculum
-> certified -> claimDaily paid 40 -> both wagers settle.

**Runbooks (item 15).** Rehearsed DeployMainnet + RegisterWorlds +
RegisterStarters + RegisterDailies on an EIP-170 anvil (30M blocks, stub CDT 18
/ USDC 6): 399 txs, 400,167,820 gas; every runtime under 24,576. FOUND:
RegisterWorlds needs `--gas-estimate-multiplier 115` on a 30M-gas chain (W2
setTrialPool 22.4M gas, forge's 130% limit 32.8M > the block).

**Sizes:** WagerEscrow 24,089 B (487 headroom; was 23,876), FieldGate 1,609,
Breeding 3,672 (was 3,316). Unchanged: WorldCampaign 24,165, PocketGP 24,164,
QRulesV1 23,930, BrainStore 23,510.

**Verified** (default profile, sparse groups, final code): A-F 25 suites /
122 tests (run as B / C / D / E-F after the 27-file A-F compile was
OOM-killed twice by concurrent agents), G-Q 18 / 114, R-Z 36 / 285: 521
passed, 0 failed; new suites WagerEscrowFielding 11, BreedingNN 6,
RegisterDailies 2. DemoParity 9 + `node test/demo-parity.js` (all 8
scenarios byte-exact; world maze 792 candidates byte-exact; no engine
change). `node test/demo-fielding.js`, `node test/demo-wager.js`. Sims:
CampaignPathSim PS_ROOT 1/2 (12 foal-rooted W1 paths, 747/747 lines equal
to the twin).

## 2026-10-04 — integration: verb-learning + w5w6-flow + audit-fixes

Merged into claude/nice-fermat-qh18kf (merge commits, in this order) on top
of e85866ac. That base already held the wager-economics and ig-community-gate
merges; the lanes were cut from d42e511c, except audit-fixes (e85866ac).
- **verb-learning** (§22): conflict only in this file.
- **w5w6-flow**: both lanes had written a campaign-trials "§22". The W5 / W6
  sections are now §23 (pre-registration) and §24 (results), and every
  reference the lane added to its own sections (docs and code comments) was
  renumbered. The lane's commit messages still say s22 / s23.
- **audit-fixes**: the CampaignPathSim header (PS_WORLDS W5 / W6 bits and
  PS_ROOT foals) and campaign-launch-runbook.md conflicted. The runbook takes
  the audit lane's rewritten deploy sequence, with the W5 / W6 flow
  registration and a stale-ghost warning added at step 4.

**Breakage that merged cleanly but was wrong** (commit "fix(qracing):
integration ..."):
- `ContentBuilder.buildFarm(tm, wc, x)`: w5w6-flow changed `x` from the
  Trial bar (10) to the W1 world id (W6 `setSources` + retention).
  test/StackHarness.sol (audit) and test/WagerHouseEdgeSim.t.sol (wager lane)
  still passed `FARM_TRIAL_BAR_X10`. That compiles, but it gives W6 the
  sources mask of world 10, so no W1 bud could branch in. Both now pass
  `r.world1Id`.
- test/fixtures/wager-parity.json: the W5 / W6 rows predicted the pre-flow
  daily families. On the merged chain the old fixture fails 66 / 72. It was
  regenerated (scripts/wager-parity-fixture.js; W6 mode = the new farmMode,
  harness daily ticks 44 / 44; the W1-W4 rows come out identical) and now
  passes 72 / 72 (WagerHouseEdgeSim, sims).
- FamilyTracks (IG lane) labelled families 5 / 6 "lane ladder" / "field".
  Kind 0 is now the flow DTRIAL / FTRIAL daily family. The families also take
  the W5 / W6 flow kinds 22-24 / 25-26 (FlowTracks.tiles), mirrored in
  demo/net-campaign.js and listed in ui/campaign.js. Test:
  CommunityGate.test_family_w5_w6_flow_kinds.
- design-vs-implementation.md item 2 (EVENT_COUNT worlds ungated) is marked
  RESOLVED, along with its table rows.

**w5w6 flag 7 closed** (campaign-trials.md §24.6): the learner change acts
only on kind-3 cars under a brain-spec mask (W3 / W4). On the merged tree,
CampaignPathSim W1 -> W5 / W6 (seed 700, all three lines) gives 1,103 / 1,103
log lines identical to the lane's chain logs, with gas within 4 per call.

**Verified on the merged tree:**
- Default suite in 22 sparse groups: 80 suites, 527 tests passed, 0 failed.
- DemoParity 9, then `node test/demo-parity.js`: all 8 scenarios byte-exact,
  world maze 792 candidates byte-exact.
- `node test/demo-wager.js` and `node test/demo-fielding.js` pass.
- Sims (FOUNDRY_PROFILE=sims): WagerHouseEdgeSim 2 / 2 (A1, 72 / 72
  parity) and CampaignPathSim (above) were run; the other 46 *Sim.t.sol
  compile (`forge build` by path, 16 groups).
- Sizes: every contract is under 24,576 B. Tightest are PocketGP 24,164,
  WorldCampaign 24,125, WagerEscrow 24,089 and QRulesV1 24,086; FamilyTracks
  is 13,251 and WorldFamilyGen (library) 21,417.
- EIP-170 anvil rehearsal (30M blocks, stub CDT / USDC) of DeployMainnet +
  RegisterWorlds (`--gas-estimate-multiplier 115`) + RegisterStarters +
  RegisterDailies: 405 txs, 416,666,265 gas, none failed. The largest tx is
  still W2 setTrialPool at 22.4M. Wiring holds (`gate() == fieldGate`, W5 / W6
  sources = W1 with retention 1 in 8, a daily ghost and 40 BYTES on W1-W6).
  The new numbers are in docs/MAINNET_DEPLOY_RUNBOOK.md §1.
- demo/campaign-data.js re-dumped from that chain: the content is unchanged
  (only the date line differed), so the file was not touched.

**Flags carried forward:**
- W5 / W6 daily ghosts (and their wager rates) are pre-flow; RegisterDailies
  still imports them, so re-pick them before go-live.
- W6 certification is 55 / 65 / 15% and W1 retention is short of 90%
  (§24.5).
- W3 line 0 is at 87% and W4 is unchanged (§22.12).
- verb-learning flag 3 ("W5 balanced lesson coverage hole") referred to the
  pre-flow W5. The flow W5 certifies 95-100% per line (§24.2), so it is
  superseded.

## 2026-10-04 lane w5w6-flow-v2: W5 pick-rule correction (campaign-trials.md §25)

- **W5 rungs are DSLOW, DLANE, DTRIAL** (the §23.2 rule's pick; the first
  lane shipped DSLOW, DLANE without a reason). `WorldBuilder._buildW5` builds
  three rungs and three 8-draw probe pools; the pooled DTRIAL Trial is
  unchanged (16 draws, tile-distinct from all three rungs).
- **Held-out:** K1 FAIL (72.5 / 67.5 / 79.5%), K2 FAIL (KEEP 74 / 93 / 71%,
  fresh W1 55 / 89 / 55%), K3 FAIL on the DSLOW and DTRIAL-lesson driller
  arms (3.6%, 4.2%). Chain (PS_WORLDS 17, seed 700) log-identical on every
  line; a graduating DTRIAL-lesson probe costs up to 29.27M gas.
- **Also:** FarmWorld.t.sol pins HARVEST WORK DONE (solo finish, whole-field
  requirement, shared-field asymmetry); WorldCampaign's pooled-Trial `ok`
  checks `pool.length != 0` again (24,167 B); demo/campaign-data.js
  regenerated.

## 2026-10-04 — integration: w5w6-flow-v2 (W5 pick-rule correction)

Merged lane/w5w6-flow-v2 (47a68f0e) into claude/nice-fermat-qh18kf on top of
the earlier 2026-10-04 integration (bcbb737a). verb-learning and audit-fixes
were already merged at their stated heads.
- **Conflicts:** campaign-trials.md, DEV-NOTES.md, campaign-launch-runbook.md,
  WorldBuilder.sol and RegisterWorlds.s.sol (comments only). The lane's s24
  is now campaign-trials §25, and its s22 / s23 references became §23 / §24.
  The same renumbering was applied to the lines that merged cleanly
  (coop-farming.md, w5-delivery-world.md, FarmWorld.t.sol, the WorldBuilder
  struct comment, and the §23.4 / §24 table and deviation lines). The launch
  runbook keeps the merged deploy sequence, with the W5 rung list updated to
  DSLOW, DLANE, DTRIAL. §0 gets a glance line, and §25.9 records the
  integration.
- **No code breakage:** nothing else hard-codes W5's rung count. RegisterDailies,
  StackHarness and the wager fixtures draw W5 dailies from the family, not
  from the rungs.
- **Verified:** default suite in 19 sparse groups, 80 suites / 530 tests, 0
  failed; DemoParity then `node test/demo-parity.js`, all 8 scenarios
  byte-exact, world maze 792 byte-exact; `node test/demo-wager.js` and
  `demo-fielding.js` pass; sims: every *Sim.t.sol compiles,
  WagerHouseEdgeSim 2 / 2, CampaignPathSim W1 -> W5 (seed 700, 3 lines)
  log-identical to the lane's chain logs; sizes all < 24,576 (WorldCampaign
  24,167 tightest); EIP-170 anvil rehearsal 414 txs / 429.5M gas, 0 failed
  (docs/MAINNET_DEPLOY_RUNBOOK.md updated); demo/campaign-data.js re-dump
  identical.
- **Flags carried:** campaign-trials §25.7 flags 10-13. Flag 10 asks whether
  to revert to DSLOW, DLANE, which would be an owner override of §23.2.
  Flag 12: a W5 probe takes 29.27M gas, within 0.73M of a 30M block. The
  W5 / W6 daily ghosts are still stale.
## 2026-10-04 — lane ghosts-dailies: every daily ghost re-picked, skill-testing solo dailies

Memo: research/dailies-difficulty.md §7 (pre-registered, commit 415b07be;
addenda §7.7-§7.8 committed before each held-out run). Base bcbb737a. All
arms NN (kind 2; kind 3 on W3 / W4) on the real product path: Genesis line
-> starter -> W1 gated curriculum -> budFromBud (W1 lineage) -> the world's
curriculum -> Trial; calibration population PathSim seeds 0-39 per line
(days 21000-21029), held-out seeds 700-739 (days 21100-21129). Twin: scratch
`gd/` (the w56 harness on this tree's demo/engine.js).

**Mechanism (code):**
- `WorldLoops.setDailyTarget(world, target)` / `dailyTarget` /
  `dailyTargetOf(world, day, target)` / events `DailyTargetSet`,
  `DailyTimed`. Racing world: the solo daily counts only within
  ceil(optimal x target / 10,000) ticks (CurriculumLib.optimalTicks of the
  day's track, cached per (day, world); bounds 10,000..50,000, as
  CommunityLoops' creator target). EVENT_COUNT world: an event minimum
  (1..16). The ghost wager is unchanged. WorldLoops now links CurriculumLib.
- FlowTracks kinds 27 SDAILY (the STRIAL program with every 13-stride
  boost-vs-road lane WEST) and 28 DMIX2 (two item / deposit pairs, each on
  opposite lane types); WorldFamilyGen family 2 -> SDAILY, 5 -> DMIX2
  (FamilyTracks kind 0 follows). DailySpecs: W5 daily 64 ticks;
  `targetOf` = W2 12,500 bps, W5 2, W6 2; `registerAll` sets them (so
  RegisterWorlds WORLD_LOOPS and DailiesSetup / RegisterDailies do).
- Mirrors: demo/engine.js (FLOW 27 / 28, familyGen, the jump-aware
  `curriculumOptimalTicks`), demo/net-campaign.js (the target in claimDaily,
  `dailyTarget` / `dailyTargetOf` reads, DailyTimed), ui/campaign.js (the
  objective line, the timed result), scripts/dump-demo-campaign.js reads
  `dailyTarget`; demo/campaign-data.js patched with exactly those dumped
  fields (W5 daily 64 ticks, dailyTarget per world) — not re-dumped from an
  anvil deploy (declared).
- script/data/daily-ghosts.json: the six §7.8 picks. test/fixtures/
  wager-parity.json regenerated (scripts/wager-parity-fixture.js, harness
  daily ticks 64 / 44).

**Measured (held-out):** every solo daily passes S1-S3 (certified 93-100%,
untrained <= 12.1%, off-world <= 12.3%, blind 0; W2 untrained 81 -> 4.8%,
W5 73 -> 12.1%). Ghosts: W1 29.7%, W2 27.1%, W6 31.1% pass every criterion;
W3 42.6% (G1 fail, no certified W3 bud is harder), W4 untrained 9.9% / off
11.1% (shared crates), W5 untrained 5.2% (fallback). Full tables in §7.9.

**Verified:** see dailies-difficulty.md §7.10 (suites, parity, sizes, chain
confirmation).

**Flags:** dailies-difficulty.md §7.11.

**Resumed on f609ae8a (dailies-difficulty §7.12-§7.15; branch
lane/ghosts-dailies-r, the lane's work recovered from its interrupted
worktree):**
- Merged f609ae8a (W5 rungs DSLOW, DLANE, DTRIAL). The W5 population was
  re-raised (held-out certifies 29 / 27 / 31 = campaign-trials §25.4,
  instrument check) and the W5 ghost re-picked: **W5.CERT.ladder.39**
  (declared fallback). Held-out: solo S1-S3 PASS (93.1 / 12.1 / 10.5), G
  27.4%, untrained 5.2% (G2 fails by 0.2, as before).
- New gate (owner: the ghost wagers are double-or-nothing): pooled certified
  wager p <= 40% (H1) and <= 5% of certified buds above 50% (H2), screened
  on calibration with K = 16 seeds, judged on held-out with K = 32. W1, W2,
  W4, W5, W6 pass (26.6-33.3%, tail <= 1.7%); W3 fails H1 at 41.9% even
  after enlarging its candidate pool to 226 certified buds (seeds 0-79):
  its certified population is near-uniform on the hurdle dailies.
- `scripts/wager-rates.js` has a `gd` harness mode
  (scripts/wager-rates-gd.js); script/data/wager-rates.json and
  test/fixtures/wager-parity.json are re-measured on the shipped ghosts.

## 2026-10-04 — lane w4-trial-gas(-v2): every player call under 24M (campaign-trials.md §26)

- Gas only, no protocol change (L1 / L1b): QBrainLib's kind-2/3/4 MLP forward
  passes share one unrolled assembly kernel (kind-3 forward 84k -> ~17k gas),
  and the race prologue's tile-class scans (src/TileScan.sol, word-at-a-time)
  and brain unpack (QBrainLib.loadWords) dropped a warm 1-tick race from 575k
  to 243k gas. Pinned bit-for-bit against the old code: test/ForwardKernel.t.sol,
  test/TileScan.t.sol. Chain logs = twin on every measured path.
- **Correction (v2, review).** The first version measured the 2-rung W5 of
  bcbb737a and claimed every call under 24M. On the integration head W5 has
  three rungs (DSLOW, DLANE, DTRIAL), and with L1 / L1b a graduating or
  failing third-rung W5 probe (6 + 8 races) still costs up to 24.64M on chain
  (5 of 3,325 probes over 24M). The lane was merged with f609ae8a (its gas
  section renumbered §25 -> §26) and re-measured (§26.8 pre-registration,
  §26.9 results).
- **W5 probes now run 5 review races, not 8** (`WorldBuilder.W5_REVIEW_RACES`,
  the pre-registered L3 lever, R* picked on calibration): W5 probe <= 21.03M on
  held-out chain (21.55M predicted). Held-out twin: W5 certification 25 / 28 /
  30 vs 24 / 26 / 30 with 8, every control arm byte-identical (no extra arm
  bud through). Every chain-measured Trial / probe / retain / daily call is now
  under 24M; the W2 Trial (22.2M) and the W5 probe (21.0M) are the tightest.
- Flags (§26.7, §26.11): W5's review cut is a protocol change (owner call);
  protocol worst-case bounds stay over 24M (W5 probe 31.0M at 11 x 44 ticks;
  unreached: sampled max 21.0M); train(n) must be batched by the UI (16M per
  kind-2 race). (The W3 / W6 ghost tails flagged in §26.7 are superseded by
  the ghosts-dailies re-pick above: per-bud tail <= 1.7% on every world.)

## 2026-10-04 — integration: ghosts-dailies-r + w4-trial-gas-v2 into claude/nice-fermat-qh18kf

- Merged lane/ghosts-dailies-r (aac239e3) then lane/w4-trial-gas-v2
  (b5988ddc). Conflicts: DEV-NOTES (both kept), demo/campaign-data.js
  (generated; re-dumped from the rehearsal chain). Details:
  campaign-trials.md §26.12.
- Verified: 543 tests / 0 failed (sparse groups), DemoParity + node parity
  byte-exact (8 scenarios + world maze), 53 sims compile, every src runtime
  < 24,576 (WorldCampaign 24,167 tightest), house-edge gate A1 PASS on every
  world (W5 also re-measured on the (6, 5)-gated population: 27.1%, tail 0%),
  EIP-170 anvil rehearsal 420 txs / 430.7M gas + RegisterGhosts 19 txs, 0
  failed.
- Open owner flags: W5 review cut 8 -> 5 is a protocol change (§26.11 flag
  6); protocol worst-case bounds over 24M (W5 probe 31.0M; §26.7 flag 2,
  §26.11 flag 7); train(n) must be UI-batched (§26.7 flag 3); W3 ghost fails
  the H1 40% band (41.9%) and W4 / W5 ghosts are declared fallbacks
  (dailies-difficulty §7.11 / §7.15); §25.7 flags 10, 11, 13 stand.

## 2026-10-04 — lane rulings-1004: gas-opt merge + owner rulings (a) (b) (c)

- **gas-opt merged** (1e9195cf): byte-exact on the CampaignPathSim W1 / W3
  product path (outcome lines identical, gas aside), DemoParity + node
  parity byte-exact. Per-call gas ~1.3-2.8x lower (research/gas-optimization.md
  §5.3): W1 training race 16.0M -> 5.8M, eval 4.2M -> 2.2M, W5 probe max
  19.9M -> 13.3M, every player call <= ~13.3M.
- **(a) the daily ghost wager's track is DRAWN AT SETTLE** (WorldLoops):
  `commitDailyWager` snapshots the frozen bud clone, the ghost, the world's
  daily FAMILY + tick budget (no track); `settleDailyWager` computes
  `k = keccak(blockhash(target), player, world, day)`, races with seed
  `uint32(k)` on `WorldDailyMaze.draw(spec, k)` (a fresh, unstored draw of the
  family, the roll's candidate rule with seeds `drawSeed(k, a)`; no valid
  candidate / no spec -> the rung picked by k) and reports the drawn track in
  `DailyWagerSettled(..., track)`. Stake <= dailyReward, double-or-nothing,
  one attempt / wallet / world / day, forfeit-when-aged-out: unchanged.
  `GHOST_SETTLE_DELAY` 4 -> 1 (earliest settle N + 2, ~24 s; argument in
  wager-house-edge.md §7.1: the delay changes WHICH builder can grind the
  seed, not how much). House edge §7.2: A1 PASS on every world; **A5 FAIL on
  W4 held-out** (one certified bud at 50.2% under bud-level selection, P4h;
  pre-registered, not re-argued; remedy = a stronger W4 ghost, a new study).
- **(b) trial-track wager RETIRED**: `challengeWorldGhost`,
  `settleWorldGhost`, `registerWorldGhost`, `worldGhost(Live)`,
  `ghostCommits`, `ghostWagered`, `ghostWins/Losses`, `frozenCarId(For)`,
  `ModeGhostUnsupported` and both events are gone; `dailyGhostOf` no longer
  falls back to a wager ghost. UI (ui/campaign.js), demo mirror
  (demo/net-campaign.js), scripts (RegisterDailies TRIAL_WAGERS gone,
  register-local-loops.sh), tests and docs follow.
- **(c) probe gate armed ATOMICALLY at registration**: `CommunityCampaign.
  armCurriculum` (creator, separate tx, refused after any training =
  front-run grief) is replaced by `armAtRegistration`, callable only by
  WorldRegistry inside `registerEntryWorld(open, rungs, name, families, gate)`
  (gate MANDATORY: probeRaces 0 reverts BadCurriculum) and
  `registerWorldFull(..., families, gate)` (opt-in: probeRaces 0 + no
  families = ungated; `registerWorld` / `registerModeWorld` stay the
  ungated shortcuts). `WorldRegistry.setCurriculumArm` is SET-ONCE by the
  deployer (DeployStack wires it). Shared `CurriculumGate` struct in
  src/CurriculumGate.sol. research/inverted-ghost.md §13.
