# Campaign Launch Runbook (assembled 2026-09-04)

Every gate recorded across the session's memos, in execution order.
Update as items close; this is the one list to check before the
campaign goes live.

## Deploy sequence (operational, needs the live deploy key) — UPDATED 2026-10-03

Rehearsed end to end on an EIP-170-enforcing anvil (stub CDT 18 dec, stub
USDC 6 dec) on 2026-10-03, and again on 2026-10-04 on the merged tree
(verb-learning + W5 / W6 flow + audit fixes: 405 txs, 416.7M gas; after the
w5w6-flow-v2 merge 414 txs, 429.5M gas; after the ghosts-dailies and
w4-trial-gas-v2 merges 420 txs, 430.7M gas (+ RegisterGhosts 19 txs); lane
rulings-1004 (gas-opt merge + rulings a/b/c) 429 txs, 433.1M gas (+
RegisterGhosts 19 txs, 8.1M), largest tx 22.4M (W2 setTrialPool), every
runtime under 24,576); gas, sizes and the post-deploy checks are in
docs/MAINNET_DEPLOY_RUNBOOK.md (§1, §3). One key does everything below: the
deployer IS the owner (no transferOwnership on the stack).

1. **DeployMainnet.s.sol** (chain 1) / Deploy.s.sol (local) — both run the
   one routine `script/DeployStack.sol::_deployStack`, so they cannot drift.
   forge first deploys the externally LINKED libraries from the deploy key
   (QRaceRunner, QRulesV1, QRulesV1Duel, BrainLearner, QRaceCkpt for the
   engine; CurriculumLib for WorldCampaign; WorldFamilyGen for
   WorldDailyMaze / FamilyTracks; 7 libraries in all). Then, in
   order: TrackManager, QRaceEngine (creates the permanent BrainStore,
   registers QRulesV1 as rules v1), Treasury(USDC), PocketGP(usdc), Bytes,
   PetNFT, WorldCampaign(usdc, treasury), MirrorChapter, WorldLoops
   (+ Treasury recorder hook), PetLens, Standings, DailyMaze, Workshop,
   WorldRegistry, Wagers, GhostPack, Tournament, Breeding(usdc, treasury),
   Genesis(engine, game, usdc, treasury) + game.setGenesis,
   CommunityCampaign, **FieldGate(PocketGP, PetLens, WorldCampaign,
   CommunityCampaign) -> WagerEscrow(engine, bytes, workshop, registry,
   fieldGate)** (moved after CommunityCampaign 2026-10-03: the gate reads
   both campaigns' buds), InvertedGhost (BRAIN on), CommunityLoops (+ both
   CC hooks, set-once), WorldDailyMaze (rollers WorldLoops +
   CommunityLoops), FamilyTracks, tracks + tiers. Every racing contract is an
   engine caller and every BYTES mover a minter. Env: CDT (18 dec), USDC (6
   dec), OWNER (= broadcaster); optional REV_DISTRIBUTOR, MANIFEST. The script
   asserts the library links, rules v1, the BrainStore writer, every
   hook / caller / SET-ONCE link (`_assertWired`, incl. `wagerEscrow.gate()
   == fieldGate` and the gate's four sources) and 16 owners.
2. **RegisterWorlds.s.sol** (TRACK_MANAGER, WORLD_CAMPAIGN, WAGER_ESCROW;
   WORLD_LOOPS optional, RegisterDailies registers the mazes anyway) — the
   GATED worlds W1-W5 (WorldBuilder.build: W1 TURNS / J3 / GOO flow rungs,
   W2 SPEED, W3 / W4 promoted kind-3 verb worlds, W5 Delivery), the three
   8-pet venues + their write-once escrow presets, and W6 Farm
   (ContentBuilder.buildFarm(tm, wc, world1Id)). W5 / W6 are on the W1 flow
   convention since 2026-10-03 (campaign-trials.md §23-§25): W5 = FlowTracks
   DSLOW, DLANE, DTRIAL lessons (the §23.2 pick rule's pick, shipped
   2026-10-04, §25; three 8-draw probe pools), the EVENT_COUNT gate with >= 1 delivery per probe
   race and 5 review races (not 8: the per-call gas budget, §26.9), a 16-draw POOLED EVENT_COUNT Trial (`setTrialPool(w5, draws, 1,
   6)`), sources W1, retention 1 in 8 + 8 retain draws; W6 = the FFIELD
   lesson, >= 2 harvests per probe race, a 16-draw pooled FTRIAL Trial
   (`setTrialPool(w6, draws, 2, 6)`), sources W1, retention armed.
   setCurriculum / setTrialPool / setBrainSpec / setRetention / setSources
   are SET-ONCE.
   MIRROR_CHAPTER is accepted and ignored (M5 retired on gated worlds).
   On a 30M-gas chain pass `--gas-estimate-multiplier 115`: W2's
   setTrialPool uses 22.4M gas, but forge's default 130% limit (32.8M)
   exceeds the block (measured on the 2026-10-03 rehearsal).
3. **RegisterStarters.s.sol** (ENGINE, GENESIS) — imports the three NN
   founder lines from script/data/genesis-stars.json into 0x57A00001..3 via
   `setBrainKind` + `setNNBrainWeights` (the brain-import path) and points
   Genesis' lines at them. The engine owner self-registers as an engine
   caller inside the broadcast (owner != caller). Re-runnable.
4. **RegisterDailies.s.sol** (ENGINE, WORLD_LOOPS; WORLD_IDS default
   "1,2,3,4,5,6", DAILY_REWARDS default 40 each)
   — NEW 2026-10-03 (audit item 9; core script/DailiesSetup.sol). Per W1-W6:
   the family-draw DAILY-MAZE spec, the certified NN DAILY GHOST imported from
   script/data/daily-ghosts.json into 0x6D6C0001..6 (registerDailyGhost),
   `registerDaily(world, reward, true)` (the solo daily's BYTES AND the max
   stake of the daily ghost wager — the ONLY ghost wager: the trial-track
   wager and its registerWorldGhost step were retired 2026-10-04, and the
   daily wager's race track is drawn at settle, research/wager-house-edge.md
   §7). It supersedes running RegisterGhosts.s.sol, which stays as
   the ghost-only re-import. 2026-10-04 (lane ghosts-dailies,
   research/dailies-difficulty.md §7): the six daily ghosts in
   daily-ghosts.json were RE-PICKED on the integrated content / learner
   (every certified calibration bud a candidate; confirmed on held-out days),
   and the daily-maze step (DailySpecs.registerAll) also sets each world's
   SOLO SKILL TARGET with `WorldLoops.setDailyTarget` (W2: finish within
   1.25x the day's optimal time; W5: 2 deliveries on the two-delivery DMIX2
   family, 64 ticks; W6: 2 harvests; W1 / W3 / W4: none). Owner-gated, the
   same key as registerDailyMaze. Known: the W4 ghost race leaks to untrained
   buds through shared crates (10-11%), the W5 ghost is a declared fallback
   (untrained 5.2%; re-picked on the 3-rung W5 of §25), and the W3 ghost is
   beaten 41.9% (band 20-40). script/data/wager-rates.json is re-measured on
   these ghosts (dailies-difficulty §7.14): every certified pooled win rate
   is < 50% (26.6-41.9%) and <= 1.7% of certified buds beat their ghost more
   often than not. 2026-10-04 (track drawn at settle, wager-house-edge.md
   §7.2): A1 PASS on every world, A5 FAIL on W4 held-out (one certified bud
   at 50.2% under bud-level selection), so `python3
   scripts/wager-house-edge.py` now EXITS 1 — OWNER FLAG: a stronger W4
   daily ghost before launch, or accept a break-even bud (-0.004 x stake per
   wager). test/RegisterDailies.t.sol runs steps 1-4 and a
   player's Genesis -> W1 -> certify -> claimDaily -> the daily wager.
   Owner flag: the 40-BYTES default is NOT calibrated against a BYTES
   budget.
5. `scripts/train-rivals.sh` (tier rivals, tabular, post-deploy; see the
   mainnet runbook §2 for the bill) and one `DailyMaze.rollDailyMaze()`.
6. mintStarter opens (3 USDC; every budding 1 USDC; breeding 2 USDC, NN
   parents supported since 2026-10-03; Trials free forever).
7. Treasury (2026-09-27): fees land in src/Treasury.sol (USDC). Once the
   Membrane Transmuter is live: deploy TransmuterSenioritySink(transmuter,
   usdc, treasury) and call treasury.setSink(adapter) (SET-ONCE);
   crank()/harvestYield() are permissionless.

## EIP-170 contract size + rules modules (2026-09-27)

- 2026-09-28: rules PINNING per world is built (ModeSpec.rulesVersion;
  research/rules-modules.md §7.1) and BrainStore is future-proof for new
  brain kinds / learning rules without a redeploy (owner-registered,
  set-once `setLearner(version)` / `setKindOps(kind)`, §4a) — the
  "generalize BrainLearner before the mainnet BrainStore" blocker is CLOSED.
- ~~QRaceEngine exceeds EIP-170~~ CLOSED 2026-09-27. The engine was 59,742
  bytes of runtime code (limit 24,576), so DeployMainnet could not succeed on
  mainnet or any EIP-170 L2. It is now split by role (design memo:
  research/rules-modules.md). Runtime sizes: QRaceEngine 11,123,
  BrainStore 19,386, QRaceRunner 22,849, QRulesV1 23,524, BrainLearner
  9,700, QRulesV1Duel 4,247, QRaceCkpt 4,368. All are under 24,576, and
  all but QRulesV1 (~24 B over) meet the ~23.5k margin target. Engine
  initcode is 31,382 (the EIP-3860 cap is 49,152). Every other src/
  contract was already under the limit. PocketGP is the closest at 23,747
  (829 B headroom), so watch it.
- Deploy: forge auto-deploys and links the 5 libraries (QRaceRunner,
  QRulesV1, QRulesV1Duel, BrainLearner, QRaceCkpt) from the broadcasting
  key. QRaceEngine's constructor creates the permanent BrainStore (owner =
  deployer, writer = engine) and registers QRulesV1 as rules version 1.
  Both deploy scripts assert this: DeployMainnet reverts LibraryNotLinked,
  and both manifests carry brainStore / qRaceRunner / qRulesV1 /
  qRulesV1Duel / brainLearner. Etherscan verification needs `--libraries`
  for each link.
- Verify in prod once: `engine.rulesModule(1) == QRulesV1`,
  `brainStore.writers(engine)`, `brainStore.owner() == OWNER`.
- Open before third-party modules and world pinning go live
  (research/rules-modules.md §7):
  1-3. ~~World pinning~~ DONE 2026-09-28 (rules-modules.md §7.1).
  4. ~~Generalize BrainLearner's per-width TD kernels~~ CLOSED 2026-09-28
     (pluggable learner + kind codec, rules-modules.md §4a).
- Chunked races: `engine.beginRace[Rules]/stepRace/finishRace` are live
  and bit-identical to runRace (test/ResumableRace.t.sol). SUPERSEDED for
  tournaments 2026-09-28: WagerEscrow tournaments are single-elimination
  BRACKETS of 1v1 races (no N-car race, no crank); the 8-car race is kept as
  a gas benchmark (test/EightPetVenues.t.sol). It runs
  NON-training races only, on rules v1. For an 8-NN-car GOOWEAVE race
  (31.9M one-shot), 20-tick chunks keep every call at or below 11.2M gas
  (5 steps). Wire it with `wagerEscrow.setResumable(engine)`.
- SCRIPTED ghost kind is live on the engine: `registerScriptedCar`,
  `validateScript`, and `brainKind == 255`. Interface:
  research/rules-modules.md §6. InvertedGhost must be an engine caller.

## Hard invariants (enforced in code, verify in prod once)

- Certified buds can never train (PetGraduated/BudIsCertified guards).
- Trial tracks are never rungs (registration revert).
- W1 Trial = the lead-in 7J ladder (`WorldBuilder.buildLeadLadder(7, 0x21,
  4)`), bar 700 (`WorldBuilder.W1_TRIAL_BAR_X10`), MEASURED 2026-09-28
  (research/inverted-ghost.md §11, test/W1TrialGrindSim.t.sol, 8 tabular
  seeds x 40 Trials): on the old bare ladder (bar 650) single-rung tabular
  memorizers certified (3J 5/8 seeds, 6J 4/8, 7J 3/8, 8J 4/8) and no bar
  separated them; on the lead-in trial all 48 memorizers pass 0/1920
  (best mean 803), the curriculum certifies 7/8 seeds 40/40 (worst 661),
  Genesis ladder-founder buds 199/200. WorldCampaign.TRIAL_BAR_X10 (650) is
  the registerWorld() default for other callers. Venturi world 600 — FLAG:
  W2 has the same single-rung memorizer hole (§11.4; one-rung venturi
  memorizers 40/40 on 9/10 seeds), not yet fixed.
- Bud carIds keccak-derived — disjoint from PetNFT ids, GHOST_BASE,
  rival ids (the engine id space is GLOBAL across caller contracts).

## Known-open before go-live

- ~~PocketGP <-> WorldCampaign interplay~~ CLOSED 2026-09-27 (owner
  ruling #3: lines are owner-registered unowned brains, Genesis as built).
  Measured gap (test/GenesisWiring.t.sol, run failing-first 3/6): Genesis
  minted the PetNFT directly, so PocketGP had NO Pet record for a starter —
  healthOfToken UNRATED forever (never wager-eligible), PetLens "not a pet",
  born starving (fedTs 0), seedBase 0 for every starter, and exposed to the
  eps-90 ramp that destroys inherited certified brains (#18/#19).
  WorldCampaign was fine (budFromPet only needs PetNFT.ownerOf). FIX: Genesis
  now hatches THROUGH PocketGP.initBredPet (Genesis is PocketGP's `genesis`,
  set via game.setGenesis — replaces the setPetMinter grant); the starter is
  `bred` (cooled schedule) and, for NN kinds, born GRADUATED (resumeTraining
  is the opt-out). Genesis constructor is now (engine, PocketGP, usdc,
  treasury).
- ~~M5 flash-card stage not registered~~ CLOSED 2026-09-27 (ruling #4): the
  rung type is MirrorChapter (quality-gated, bound to a world; flash cards in
  8-race alternating blocks, eps arc continues the bud's youth arc, re-imprint
  = rebirth via WorldCampaign.budGeneration). Content registered for W1 by
  RegisterWorlds (script/ContentBuilder.buildM5, env MIRROR_CHAPTER): deck =
  Gate3 1J pair + CurriculumM5Sim mirror salts 0x01/0x02 (completed to true
  pairs), held-out exam = fresh-id 1J pair, bar 115 (MEASURED, 1J only).
  Product path reproduces readers at 11-17%/draw (test/MirrorChapterSim);
  test/M5Chapter.t.sol pins reader-pass / blind-fail / memorizer-fail.
- Economy: CLOSED 2026-09-27 — Trials FREE FOREVER; world stake costs
  nothing beyond the bud fee. ALL fees now USDC (6 decimals) to the q-racing
  Treasury: hatch 3, Genesis starter 3, bud 1 (WorldCampaign +
  GhostChallenge), breed 2.
- ~~8-pet venues not registered~~ CLOSED 2026-09-27 (rulings #7/#8):
  GOOWEAVE/BOOSTGLIDE/PAIRMERGE registered by RegisterWorlds
  (ContentBuilder.buildVenues, env WAGER_ESCROW) with write-once
  WagerEscrow venue presets (maxTicks 100/100/60, contentionMode 1,
  Lane Blotto) that OVERRIDE the creator's Content on every pot on those
  tracks. Paid 8-pet races = a WagerEscrow tournament (BYTES entry, top 3
  paid at n>=7) — verified on all three venues (test/EightPetVenues.t.sol:
  settle 8.1-9.1M gas with 8 tabular entrants, PAIRMERGE 8-dud grind 12.3M at
  the preset 60). LAUNCH FLAG (measured 2026-09-27, same test): 8 UNTRAINED
  NN (kind-2) entrants grinding the cap cost 30.2M (GOOWEAVE @100), 34.7M
  (BOOSTGLIDE @100), 19.4M (PAIRMERGE @60) to settle — the first two exceed
  a 30M block. RESPONSE (2026-09-27): (1) REFUND TIMELINE shipped —
  every tournament carries a creator-set refundAfter (default 7 days,
  bounds 1-90 days); after it anyone can refundTournament an unsettled pot
  (Open, Locked or mid-crank), so stakes can no longer be stuck; (2)
  CHUNKED SETTLEMENT shipped escrow-side (crankTournament) but needs the
  engine to implement IResumableRace (beginRace/stepRace/finishRace — spec
  in WagerEscrow.sol) and WagerEscrow.setResumable(engine) (set-once) —
  ENGINE-SPLIT LANE ITEM; until then only single-tx settle exists and NN
  8-car pots on GOOWEAVE/BOOSTGLIDE would simply time out into refunds.
  No-engine-change alternative measured: 4-car heats cost 13.1/13.5/8.5M
  per tx (see DEV-NOTES) — viable but changes the race format.
- Co-op farming (ruling #10): W6 "Farm" registered by RegisterWorlds
  (ContentBuilder.buildFarm) — see research/coop-farming.md "W6 FARM WORLD".
  W6 daily is now supported (WorldLoops scores the world's own event class).
  Trial bar RAISED 15 -> 20 (2026-09-27 v2 measurement, 5 buds/arm x 40:
  a blind bud reached 16, so 15 was not grind-proof; intended means 26-40).
  Flag: a one-lane memorizer passes like an intended bud.
- ~~DEPLOY WIRING still to apply~~ DONE 2026-09-28 (script/DeployStack.sol;
  simulated + broadcast to an EIP-170-enforcing anvil). Still post-deploy:
  treasury.setSink(TransmuterSenioritySink) once the Transmuter is live
  (SET-ONCE; the sink is deliberately unset at deploy and asserted unset).
  `wagerEscrow.setResumable` no longer exists (tournaments are 1v1 brackets).
- UI: DEV-NOTES.md queue (birth animation, lever readouts, slot
  board, tree view, policy heatmap). demo/engine.js now carries
  ENGINE.chain — a byte-exact port of QRaceEngine (NN kinds 1-4,
  kind 3/4 verbs, P2/P3, L2) verified 2026-09-27 by
  test/DemoParity.t.sol + test/demo-parity.js (8 scenarios); the
  tier/daily/ghost/arena demo races still run the legacy twin.
- P3: S1 shipped (crates); S2 building (kind 3 + SHOOT/JUMP + mask +
  PROMOTE); S3 = W3/W4 content (w3-shooting-world.md drafted).
- W5 / W6 (UPDATED 2026-10-03, campaign-trials.md §23-§24): both rebuilt
  on the W1 flow convention with W1 retention armed and pooled EVENT_COUNT
  Trials. Held-out: W5 certifies 95-100% per line; W6 15-65% (flag). W1 kept
  in 60-84% (W5) / 33-87% (W6) of KEEP calls (flag). Engine rule HARVEST
  WORK DONE (rules v1). The W5 / W6 daily ghosts were re-picked on the
  flow families on 2026-10-04 (all six worlds; dailies-difficulty.md §7,
  W5's daily is now the two-delivery DMIX2 family; W5's ghost re-picked again
  on the 3-rung W5, §7.13). Older history:
- W5 Delivery (UPDATED 2026-09-30, research/dailies-difficulty.md §5):
  NN buds now certify W5 — rungs R0 + four LANE LADDERS, lane-ladder Trial,
  trialBarX10 14 (NN #32 grind); W6 Farm bar 32 (NN #32 grind; bar 20 passed
  untrained NN buds). Engine: NN WORK/HOLD senses, per-car items (ACTOR
  credit), CARRY WORK DONE, pickup hindsight credit, no P1 wall stamp in
  EVENT_COUNT races, delivery done-first tie-break. Dailies: DailySpecs.
  registerAll registers FAMILY-DRAW specs (w = 1, h = family); certified NN
  daily ghosts for W1-W6 in script/data/daily-ghosts.json
  (RegisterGhosts.s.sol; re-picked 2026-10-02 on calibration days, confirmed
  on held-out days: campaign-trials.md §20). The paragraph below is the pre-NN history:
- W5 Delivery: trialBarX10 is 12, MEASURED 2026-09-06 via the
  #32-protocol grind lane (test/W5DeliverySim.t.sol, three 40-attempt
  arms: INTENDED 40/40, BLIND and MEMORIZER 0/40) — see
  research/w5-delivery-world.md for content, seam, and the full
  measurement protocol. Its EVENT_COUNT bar is INVERTED vs every
  other campaign world (higher deliveries certifies, not lower
  finish-time), so do not copy the W3/W4 grind-hardening number
  convention when reading it. Launch flag (superseded 2026-10-04): the
  racing-only trial-track wager ghost is RETIRED (registerWorldGhost is
  gone); the daily ghost wager runs on mode worlds too (DailyRaceLib scores
  by the world's objective), and W5's daily IS
  supported (mode-aware claimDaily pays on >=1 delivery, never on the
  structurally-false `fin`) — no separate operational gate needed.
- Sensors/conformance: q-racing is q-racing-scoped — none of the
  membrane-core protocol gates apply, but the repo-level CI (default
  suite incl. replay-hash) is the regression bar for every commit.

## L2 step 4 follow-ons (creator modeSpec registration, 2026-09-06)

Registration layer SHIPPED in WorldRegistry.sol (registerModeWorld /
worldModeSpec / ModeCfgLib; fee removed per owner ruling). Wiring
follow-ons for a later merge pass — none of these files were edited by
the step-4 lane:

1. Deploy.s.sol / DeployMainnet.s.sol: NO change required — the
   WorldRegistry constructor signature is unchanged (cdt +
   revDistributor retained; revDistributor is now the creatorless
   wager-rake sink per the ruling addendum, not a fee sink). Verify the
   REV_DISTRIBUTOR env var still points at the protocol
   RevenueDistributor at mainnet deploy.
2. Community-campaign consumer (the future WorldCampaign-style contract
   that reads WorldRegistry.worldSpec): after building its RaceCfg for
   a rung/trial race, add the one-liner
       (, WorldRegistry.ModeSpec memory m) = reg.worldModeSpec(worldId);
       cfg = ModeCfgLib.applyMode(cfg, m);
   applyMode is a no-op for plain racing worlds, so call it
   unconditionally. WorldCampaign's train/trial already do this; as of
   the 2026-09-06 W5 go-live pass WorldLoops does too (mode-aware
   claimDaily + applyMode at ghost settle, reading the new
   WorldCampaign.worldMode view).
3. Wager lane: price/permit mode worlds off worldModeSpec(worldId)
   (hasMode + winCondition tell you the game type; the spec is
   immutable so a pot can cache it). (2026-10-04: the racing-only
   trial-track wager and its registerWorldGhost guard are retired; the
   daily ghost wager — DailyRaceLib-scored, mode-aware — is the only
   ghost wager.)
4. UI/app: worldModeSpec is the single read for rendering a world's
   mode badge (FINISH_ORDER/ELIMINATION/EVENT_COUNT), HP, rewards, and
   declared tile classes; reserved classes (0x50..0xC0) should render
   as "coming soon" tiles — they PLAY as plain road until their engine
   rows ship (TileTable inert-degrade).
5. When a reserved class's engine behavior row lands (HAZARD first,
   likely), REMOVE its byte from the reservedClass speed-clamp only if
   its behavior wants a non-road speed — the registration whitelist
   needs no change (already enabled).

## Wager-escrow follow-ons (creator-revenue spine, 2026-09-06)

WagerEscrow.sol SHIPPED (P2P escrow + N-entrant tournament, ~3% rake
split world/track creator, creatorless -> RevenueDistributor; owner
rulings + rake addendum, research/l2-rules-as-data.md). Wiring +
launch gates for the deploy pass:

1. Deploy.s.sol — DONE: WagerEscrow deployed after WorldRegistry and
   wired with engine.setCaller(escrow) (runRace + setBrainKind/
   breedBrains for the commit-scoped frozen clone) + game.setTokenMinter
   (escrow) (burn stakes, mint payouts/refunds/rake), constructor takes
   (engine, token, Workshop-as-IWorkshopPublisher, WorldRegistry-as-
   IWorldRegistryView, REV_DISTRIBUTOR). MIRROR THIS INTO
   DeployMainnet.s.sol before mainnet (not edited by this lane) —
   including the mainnet ownership assertion for the escrow's owner.
2. ~~REV_DISTRIBUTOR env var / BYTES-aware sink~~ MOOT (owner ruling
   2026-09-27): the rake goes ONLY to creators. A creatorless half is not
   taken (stays in the pot); both-creatorless => rake 0. WagerEscrow has no
   revDistributor / setRevDistributor any more and its constructor dropped
   that argument (deploy scripts must follow — see DEV-NOTES 2026-09-27).
3. Interface dependency: the escrow reads WorldRegistry.worldSpec
   (first return = creator) and Workshop.publisherOf(trackId).
   VERIFIED 2026-09-06 at the step-4 landing: the registerModeWorld
   WorldRegistry keeps `creator` as worldSpec's FIRST return value
   (WorldRegistry.sol worldSpec views) — the escrow's
   IWorldRegistryView truncated decode stays sound. publisherOf is an
   O(entries) scan; fine at propose/create frequency (Workshop already
   flags the O(1) mapping as its v2 optimization).
4. rakeBps: DEFAULT 300 (3%), owner-tunable up to the code cap 1000
   (10%) — under owner re-examination (settable to 0, no code change). The
   only other owner surface is the WRITE-ONCE venue preset per track
   (registerVenue); the owner can never touch escrowed stakes.
5. ~~No PetNFT ownership/health/scoutable gate on the fielded car~~
   CLOSED 2026-10-03 (audit item 1): src/FieldGate.sol — a player fields
   only their OWN HEALTHY pet or their OWN campaign / community bud (no
   scouting in the escrow: it has no 70/30 split); founder lines, ghosts,
   clones and retired studs are refused; the proposer freezes at propose
   (test/WagerEscrowFielding.t.sol fails 0/11 on the pre-fix code, passes
   11/11). Still v1 scope: tournament fields cap at 8 (engine car limit);
   mode wagers (deathmatch/harvest) work but racing-first at launch.

## Community campaign + Inverted Ghost toggle (2026-09-27)

Design memo: research/inverted-ghost.md. Status: built, tested and WIRED
into both deploy scripts (2026-09-28, script/DeployStack.sol).

1. Deploy wiring — DONE 2026-09-28, in this order:
   1. `CommunityCampaign(engine, worldRegistry, petNFT, worldCampaign)`
   2. `InvertedGhost(engine, worldRegistry, workshop, trackManager, petNFT,
      communityCampaign, worldCampaign, cdt, bytes, true)`. The last
      argument turns the BRAIN ghost kind ON; it doubles as a kill-switch.
   3. `CommunityLoops(engine, worldRegistry, communityCampaign, cdt,
      bytes)`.
   4. `communityCampaign.setInvertedGhost(ig)` and
      `communityCampaign.setLoops(loops)`. Both SET-ONCE, deployer only.
   5. `engine.setCaller(x, true)` for communityCampaign, ig and loops.
2. Hard invariants, enforced in code and by tests:
   - A pet enters any community world ONLY as a bud. The parent brain is
     byte-identical before and after bud, train, trial and branch
     (tabular and NN).
   - Community bud ids use their own keccak domain "CC.bud"; BRAIN ghosts
     use "IG.ghost".
   - Certified buds never train again.
   - For an entry world, the trial is checked against the inherited trial
     track, both by id and by content at enrolment.
3. Fees:
   - Community budding is FREE, because community worlds have no BYTES
     faucet. Any faucet later wired to them must bring its own sybil gate.
   - The only fee: a bud into an ENROLLED entry of a LIVE (unwon) IG pays
     the IG's fee. The asset is CDT or BYTES; the amount is set by the
     poster (0 means free).
   - That fee is split into the poster's owner fee (immutable, anything
     up to 100%, pull-based) and the pot.
   - SUPERSEDED 2026-09-28: ANY world's creator (incl. IG worlds) chooses
     DAILIES at creation (WorldRegistry.DailiesTerms: asset, bud fee,
     owner share, payout params); the pot also takes permissionless
     deposits; never minted. After an IG is won, bud fees go to its dailies
     pot (or only the owner share is charged if it has none).
   - The pot pays 50/50 to the curriculum author and the certifying
     player. There is no protocol rake.
   - There is NO deadline: the pot runs until someone wins.
4. Live ghost kinds at launch: TIME_BAR, BRAIN and (2026-09-28) SCRIPTED.
   - A TIME_BAR bar must pass the on-chain sanity band: not trivially
     passable by an all-DNF car, and not physically impossible.
   - Posters pick bars from the calibration sim
     (`test/CalibrateTrialSim.t.sol`, run in the sims profile).
5. Owner flags to clear before opening IG challenges publicly: see
   inverted-ghost.md §7 (fee farming with no cap and no deadline, locked
   pots; the scoredAttempts cap is REMOVED and the dailies formula is
   creator-set, both ruled 2026-09-28).


## Dailies v2: world mazes + head-to-head ghost + tiers (2026-09-28)

Design + numbers: research/DEV-NOTES.md "World + community dailies v2";
community side: research/inverted-ghost.md §9.1.

1. Deploy (DONE in `script/DeployStack.sol`, both scripts):
   - `WorldDailyMaze(tm)` is deployed and made a TrackManager author.
   - Its rollers are WorldLoops and CommunityLoops.
   - `worldLoops.setDailyMaze` (owner, SET-ONCE) and
     `communityLoops.setDailyMaze` (deployer, SET-ONCE) are called.
   - `_assertWired` checks all of it. DeployMainnet asserts
     `worldDailyMaze.owner() == OWNER`. The manifest key is
     `worldDailyMaze`.
2. Campaign worlds (owner):
   - Register the maze spec: `registerDailyMaze(worldId, spec)` via
     RegisterWorlds `WORLD_LOOPS`. It is validated by DailyMazeLib against
     the world's ModeSpec. `w == 0` restores the legacy rung daily. A change
     takes effect from the next unrolled day.
   - Register the daily ghost: `registerDailyGhost(worldId, carId,
     enabled)`. It must be certified stock the owner minted. Mode worlds
     are allowed.
   - Register the SOLO SKILL TARGET (2026-10-04): `setDailyTarget(worldId,
     target)` — racing worlds 10_000..50_000 bps of the day's optimal time
     (CurriculumLib.optimalTicks, cached per day; `DailyTimed` reports ticks
     vs target), EVENT_COUNT worlds an event minimum 1..16, 0 = off. The
     shipped values are DailySpecs.targetOf (registerAll sets them). It
     gates only claimDaily's reward; the ghost wager is unchanged.
   - Rewards (owner rulings 2026-09-29 + 2026-10-03): `dailyReward` for
     the SOLO daily, once per day per (player, world). The ghost race is the
     daily WAGER, double-or-nothing: a win mints 2x stake, a loss burns the
     stake. Stake cap = the world's `dailyReward` (`wagerMaxStake`); no
     budget, uncapped. Watch `wagerBurnedTotal` / `wagerMintedTotal`.
     2026-10-04: the wager's race TRACK is drawn at settle (a fresh draw of
     the world's daily family keyed by keccak(blockhash(commit + 1), player,
     world, day)), so a bettor cannot pre-simulate the matchup; commit ->
     seed block is + 1 (settle from ~24 s after the commit; forfeit after
     256 blocks, ~51 min). The trial-track wager is retired.
     research/wager-house-edge.md §7: the house-edge gate (A1 + A5; §7.2:
     A1 PASS everywhere, A5 FAIL on W4 by one bud at 50.2%). The
     old "ghost tier = 2x reward" path is gone.
3. Community worlds (creator, at creation, immutable): the dailies terms
   carry `maze`, `ghostKind` (NONE | WORLD | BRAIN) and `ghostMultBps`
   (10_001..30_000).
   - For a BRAIN ghost, the creator calls
     `communityLoops.snapshotDailyGhost(world, srcWorld, srcSlot)` ONCE.
   - The ghost tier is paid from the pot. Nothing is minted.
4. Hard invariants (tests):
   - The PocketGP daily is byte-identical (golden digests).
   - The maze is a pure function of (space, world, day).
   - A roll is stored once, and a failed day falls back to the rung.
   - Every roll is under 15M gas (worst case measured 13.35M at the 13x13
     bound).
   - The daily ghost is never mutated (noLearnMask 3), and solo-daily
     retries replay identically. The daily WAGER's seed AND track come
     from a future blockhash (not pre-simulable); its bud is an exact frozen clone taken
     at commit (a certified bud can still be REBORN mid-flight, so the clone
     is the freeze).
5. Open before go-live (owner flags, DEV-NOTES list):
   - (1) Calibrate daily difficulty with certified buds and set the rewards
     from it. PARTIAL 2026-10-03: difficulty measured (dailies-difficulty.md
     §5-§6); rewards are now REGISTERED by RegisterDailies (default 40 BYTES
     per world) but the amount is still an uncalibrated owner number.
   - (2) ~~Contact ON makes the duels blank-brain coins~~ resolved: buds
     and clones inherit duel brains (learners merge); no-contact remains a
     one-line switch if a pure time race is wanted.
   - (3) Items and plots are shared between the cars.
   - (4) Community same-day memorization via budFromBud.
   - (5) Should the community maze spec be mandatory?
   - (6) W5/W6 need a certified mode daily ghost.
6. MEASURED 2026-09-29 (research/dailies-difficulty.md, NN product-path
   buds): (1) the maze dailies are UNWINNABLE for certified NN pets on every
   world (certified solo 0-14%) and no DailyMazeSpec inside the bounds fixes
   it (sweeps); a family-draw daily (fresh lead-in ladder per day) measures
   S 79% / ghost-beat 34% / untrained 35% / 16% on W1 — recommended, not
   built. (3) shared plots (W6) stay a skill check; shared items (W5) make
   the race a race to the items — per-car items recommended. (6) daily
   ghosts: `RegisterGhosts.s.sol` (ENGINE, WORLD_LOOPS, WORLD_IDS) imports
   script/data/daily-ghosts.json — certified NN ghosts for W1, W2, W6
   (test/RegisterGhosts.t.sol). W3/W4: no NN pet can certify (no promote to
   kind 3). W5: no NN pet can certify (NN flag-7 decoder alias, memo §1.5).
   Run it after RegisterWorlds (with WORLD_LOOPS) and RegisterStarters.

## 2026-09-28 owner rulings (implemented)

- **Tournaments = single-elimination brackets of 1v1 races** (WagerEscrow):
  2..8 entrants, byes per Tournament.sol (odd one out leads the next round),
  every match settled PERMISSIONLESSLY (`settleMatch(id, k)`) on the round's
  future blockhash (re-arms if stale), 3rd-place match between the
  semifinal losers when 3 places are paid (n >= 7). Payouts 8/7 -> top 3
  (3/2/1), 6/5 -> top 2, 4..2 -> winner-take-all. Refund window (creator-set,
  default 7 d) covers a stalled bracket. Tests: test/WagerEscrowBracket.t.sol,
  test/WagerEscrow.t.sol, test/EightPetVenues.t.sol.
- **Cranker tip**: whoever settles a match (or refunds) earns
  `pot * tipBps / 10_000`, creator-set at creation (default 25 = 0.25%/match);
  code cap tipBps * maxMatches <= 200 bps (2% of the pot across the whole
  bracket). FLAG: 1v1 wager settles carry no tip (only tournaments); and a
  refund pays one tip to the refunder, taken from what entrants get back.
- **Dailies chosen at world creation** for any community world incl. IG
  worlds (WorldRegistry.DailiesTerms; CommunityLoops.fund is permissionless);
  **IG phase switch** (winner's pot while live, dailies pot after the win, or
  owner share only if no dailies). research/inverted-ghost.md (top update).
- **Scored-attempt cap removed** (InvertedGhost). **GhostChallenge retired.**
- **SCRIPTED ghosts live** (research/inverted-ghost.md §3 / update).

## Probe-gated curriculum (owner rulings 2026-09-30, implemented)

research/campaign-trials.md is the doc of record. Player protocol the UI
teaches: train the lowest OPEN rung (16 races/tx), run its 🔬 probe after
each tx (free, eval-only; 6 fresh family draws + 8 review races over the
graduated rungs (W5: 5 review races, the per-call gas budget, campaign-trials
§26.9), each within 1.5x the draw's optimal time); passing
GRADUATES the rung (locked against training, the next rung opens); a rung
that eats ~800 races is a rebirth signal; when every rung is graduated, take
the Trial. Later-rung training rehearses graduated rungs 1 race in 4 at half
NN alpha (automatic, on chain). Measured (3 starter lines x 180 seeds, exact
on-chain protocol): W1 93-94% certify with every rung still passing a fresh
probe; W2 98-99% of W1-certified buds.
Hard facts for ops:
- setCurriculum / setTrialPool / setBrainSpec are SET-ONCE per world; a
  world's gate cannot be retuned — register a new world instead.
- Per-call gas (research/campaign-trials.md §26.6 and, for the shipped 3-rung
  W5, §26.9; 2026-10-04, on chain, NN buds on the product path; calibration +
  held-out seeds and the twin-predicted worst paths). Budget: 24M per player
  transaction. RE-MEASURED after the gas-opt merge (research/
  gas-optimization.md §5.3, lane rulings-1004): the same CallGasSim path
  (max per call) before -> after; the worst-path numbers of the first table
  scale by about the same factor (byte-exact merge).

  | world (bud kind) | probe (worst path, pre-merge) | retain | Trial |
  |---|---|---|---|
  | W1 (2) | 19.5M | - | 19.8M |
  | W2 (2) | 17.1M | 11.3M | **22.2M** |
  | W3 (3) | 9.1M | 7.3M | 13.3M |
  | W4 (3) | 14.5M | 7.5M | 19.1M |
  | W5 (2) | 21.0M (5 review races; 24.6M with 8) | 11.7M | 18.9M |
  | W6 (2) | 13.3M | 11.7M | 18.2M |

  | world | probe (CallGasSim max) | retain | Trial |
  |---|---|---|---|
  | W1 | 18.6M -> 11.4M | - | 18.5M -> 10.7M |
  | W2 | 16.0M -> 10.4M | 10.3M -> 6.3M | 17.1M -> 10.4M |
  | W3 | 5.9M -> 4.8M | 5.8M -> 4.2M | 9.8M -> 7.4M |
  | W4 | 11.1M -> 8.2M | 6.1M -> 4.4M | 15.1M -> 10.8M |
  | W5 | 19.9M -> 13.3M | 11.2M -> 6.7M | 15.2M -> 10.2M |
  | W6 | 11.7M -> 7.7M | 10.7M -> 6.4M | 18.0M -> 11.6M |

  Daily loop (CallGasSim, every world, 8 days, final tree of lane
  rulings-1004): rollDaily <= 5.2M, claimDaily <= 3.0M (was 4.0M),
  commitDailyWager <= 3.3M, settleDailyWager <= 8.2M (W5; the race plus the
  settle-time track draw; 6.9M before the merge on the day's maze). The
  trial-track wager is retired. train(n) is NOT bounded per call (W1 kind 2:
  ~5.9M per race, was 16M; W4 kind 3: ~2.6M, was 5M): `train(4)` fits a 30M
  block on W1-W4. The W2 Trial and the W5 probe keep the least headroom of
  the modeled worst paths: re-measure them after any W2 / W5 content, rung
  or tick-budget change. W5's gate reviews 5 graduated-rung races, not 8
  (`WorldBuilder.W5_REVIEW_RACES`, §26.9). Keep new
  pooled-Trial families <= ~40 optimal ticks per draw.
- W2-certified buds are venturi specialists (their flow driving is gone):
  W3/W4 should be entered from W1-certified buds (the UI's branch modal
  lists every certified source).

## Trial lock, stop rule, lineage retention (owner rulings 2026-10-02, implemented)

research/campaign-trials.md §9-§14 is the doc of record. What changed for
players and ops:
- **The Trial is LOCKED** on gated worlds (W1-W4) until every rung graduated
  and every lineage world is retained (`TrialLocked`). The UI shows a 🔒
  Trial button listing what is missing.
- **The stop rule**: a rung trains at most 16 races between probes of it
  (`ProbeDue`); probe it (pass or fail) to train on. The documented protocol
  (train 16, probe) is unchanged.
- **W1 is three rungs**: TURNS, J3, GOO (J1 cut by the rung-necessity
  ablation; its tracks stay built so track ids are stable). Measured:
  99 / 100 / 97% certify per starter line, median 592 / 272 / 1,136 races.
- **Lineage retention** (`setRetention`, set-once): a bud budded from a
  certified bud must pass 🧭 `retain()` on fresh draws of every world its
  lineage certified (after its last rung graduated) before its Trial opens.
  Armed: W2 (8 races, lineage rehearsal 1 in 4), W3/W4 (3 races). W3/W4
  accept W1 sources only (`setSources`, owner-settable).
- **W2 is currently uncertifiable** under the retention rule (its venturi
  content and W1's flow content do not coexist in one NN: 0-3% at every
  rehearsal rate, §13). Restoring the old W2 is a one-line removal of
  `wc.setRetention(r.world2Id, ...)` in WorldBuilder._armSkills — an owner
  call; the intended fix is flow-compatible W2 content (content lane).
- **M5 MirrorChapter is retired on gated worlds** (`GatedWorld`); RegisterWorlds
  no longer registers it on W1.
- `PocketGP.resumeTraining` refuses graduated NN pets (Genesis starters).
- `WorldCampaign.prereqsOf` was removed (EIP-170); every shipped curriculum is
  linear (scripts/dump-demo-campaign.js derives it).
- Gas: retain() races are capped at their bar; see §14 for the measured
  kind-2 / kind-3 numbers.
