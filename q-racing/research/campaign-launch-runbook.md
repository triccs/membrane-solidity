# Campaign Launch Runbook (assembled 2026-09-04)

Every gate recorded across the session's memos, in execution order.
Update as items close; this is the one list to check before the
campaign goes live.

## Deploy sequence (operational, needs the live deploy key) — UPDATED 2026-09-05

1. Deploy.s.sol / DeployMainnet.s.sol — deploys + wires ALL TEN
   contracts (engine, TrackManager, PocketGP, PetNFT, WorldCampaign
   [CDT fees], Genesis, MirrorChapter, GhostChallenge, WorldRegistry,
   WorldLoops) with caller/minter registrations, manifest, mainnet
   ownership assertions.
2. RegisterWorlds.s.sol — registers W1 Movement (bar 650), W2 Venturi
   (600), W3 Jumping (600 MEASURED, ungrindable), W4 Shooting (700
   MEASURED), W5 Delivery (registered via
   `wc.registerWorldMode(rungs5, w5Trial, false, 12, 100, 44, w5Mode)`
   — the CARRY mode spec, bar 12 MEASURED (2026-09-06 via the #32
   grind lane, see research/w5-delivery-world.md). From the deploy
   key.
3. RegisterStarters.s.sol — imports the three founders from
   script/data/genesis-stars.json (ladder sprinter / ring ace /
   balanced) via setNNBrainWeights -> Genesis.setStarterLine. NOTE:
   the engine owner must SELF-REGISTER as an engine caller inside the
   broadcast (owner != caller). Re-runnable.
4. WorldLoops follow-ons (documented in RegisterWorlds.s.sol tail):
   registerDaily(worldId, rewardBytes) per world, INCLUDING W5 — claimDaily
   is mode-aware as of the 2026-09-06 W5 go-live pass (applies the world's
   frozen ModeSpec via ModeCfgLib; W5's EVENT_COUNT daily pays on >=1
   delivery, never on `fin`, which is structurally false under EVENT_COUNT's
   noFinish) — and registerWorldGhost(worldId, certifiedGhostCarId) for the
   RACING worlds only: the call REVERTS (ModeGhostUnsupported) for any
   non-FINISH_ORDER world, so W5 gets NO wagered ghost until a mode-duel
   settle design is measured (the wager-lane ruling below, now enforced in
   code, not op discipline). Economics + ghost stock are owner judgment
   (ghost brains minted like starter lines).
5. mintStarter opens (3 USDC; every budding 1 USDC; Trials free forever).
6. Treasury (2026-09-27): fees land in src/Treasury.sol (USDC). Post-deploy,
   once the Membrane Transmuter is live: deploy TransmuterSenioritySink(
   transmuter, usdc, treasury, onboardedTrancheAssets[]) and call
   treasury.setSink(adapter) (SET-ONCE); crank()/harvestYield() are
   permissionless. treasury.setRecorder(worldLoops) is SET-ONCE — see the
   WorldLoops hook note under "Wager-escrow follow-ons".

## EIP-170 contract size + rules modules (2026-09-27)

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
  1. Add `rulesVersion` to the world ModeSpec.
  2. At bud/clone creation, call `engine.bindRules(child, v)` BEFORE the
     brain is copied in.
  3. Race with `runRaceRules`.
  4. Generalize BrainLearner's per-width TD kernels BEFORE the mainnet
     BrainStore deploy. The learner is linked into the permanent store.
- Chunked settle: `engine.beginRace/stepRace/finishRace` (IResumableRace)
  is live and bit-identical to runRace (test/ResumableRace.t.sol). It runs
  NON-training races only, on rules v1. For an 8-NN-car GOOWEAVE race
  (31.9M one-shot), 20-tick chunks keep every call at or below 11.2M gas
  (5 steps). Wire it with `wagerEscrow.setResumable(engine)`.
- SCRIPTED ghost kind is live on the engine: `registerScriptedCar`,
  `validateScript`, and `brainKind == 255`. Interface:
  research/rules-modules.md §6. InvertedGhost must be an engine caller.

## Hard invariants (enforced in code, verify in prod once)

- Certified buds can never train (PetGraduated/BudIsCertified guards).
- Trial tracks are never rungs (registration revert).
- Trial bar 650 (grind-proof, finding #32); venturi world 600.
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
- DEPLOY WIRING still to apply after the engine split lands (both
  Deploy*.s.sol): USDC (env / MockUSDC) + Treasury(usdc);
  PocketGP(engine, tm, usdc) + game.setTreasury(treasury);
  WorldCampaign / GhostChallenge / Breeding (.., usdc, treasury);
  Genesis(engine, game, usdc, treasury) + game.setGenesis(genesis) (drop
  setPetMinter); WagerEscrow 4-arg ctor (no REV_DISTRIBUTOR);
  treasury.setRecorder(worldLoops) + worldLoops.setTreasury(treasury);
  later: wagerEscrow.setResumable(engine) once IResumableRace exists and
  treasury.setSink(TransmuterSenioritySink) once the Transmuter is live;
  mainnet: assert usdc.decimals()==6 + owner assertions for Treasury.
- UI: DEV-NOTES.md queue (birth animation, lever readouts, slot
  board, tree view, policy heatmap). demo/engine.js now carries
  ENGINE.chain — a byte-exact port of QRaceEngine (NN kinds 1-4,
  kind 3/4 verbs, P2/P3, L2) verified 2026-09-27 by
  test/DemoParity.t.sol + test/demo-parity.js (8 scenarios); the
  tier/daily/ghost/arena demo races still run the legacy twin.
- P3: S1 shipped (crates); S2 building (kind 3 + SHOOT/JUMP + mask +
  PROMOTE); S3 = W3/W4 content (w3-shooting-world.md drafted).
- W5 Delivery: trialBarX10 is 12, MEASURED 2026-09-06 via the
  #32-protocol grind lane (test/W5DeliverySim.t.sol, three 40-attempt
  arms: INTENDED 40/40, BLIND and MEMORIZER 0/40) — see
  research/w5-delivery-world.md for content, seam, and the full
  measurement protocol. Its EVENT_COUNT bar is INVERTED vs every
  other campaign world (higher deliveries certifies, not lower
  finish-time), so do not copy the W3/W4 grind-hardening number
  convention when reading it. Launch flag: racing-only wagered ghosts
  is now ENFORCED in code (WorldLoops.registerWorldGhost reverts
  ModeGhostUnsupported for W5/any mode world) and W5's daily IS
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
   immutable so a pot can cache it). Racing-only wagered ghosts at
   launch is now ENFORCED in WorldLoops.registerWorldGhost (reverts
   ModeGhostUnsupported for non-FINISH_ORDER worlds); flip mode worlds
   on by lifting that guard together with a measured mode-duel settle
   design.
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
5. v1 scope reminders (not blockers): no PetNFT ownership/health/
   scoutable gate on the fielded car (clone race is non-destructive;
   graft the Wagers consent gate later if wanted); tournament fields cap
   at 8 (engine car limit); mode wagers (deathmatch/harvest) work today
   but recommend racing-first at launch until mode measurement history
   accumulates (matches the WorldRegistry step-4 note 3).

## Community campaign + Inverted Ghost toggle (2026-09-27)

Design memo: research/inverted-ghost.md. Status: built and tested
(test/CommunityCampaign.t.sol, test/InvertedGhost.t.sol). NOT yet in the
deploy scripts.

1. Deploy wiring (follow-up for the deploy-script lane). Run in this order:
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
   - A NORMAL world's owner may switch on fee-funded DAILIES
     (CommunityLoops). Its bud fee is split into the owner share and a
     daily pool. The daily pays achievers from that pool only (never
     minted), with the payout formula bounded per day.
   - The pot pays 50/50 to the curriculum author and the certifying
     player. There is no protocol rake.
   - There is NO deadline: the pot runs until someone wins.
4. Live ghost kinds at launch: TIME_BAR and BRAIN. SCRIPTED waits on the
   engine-side interface in inverted-ghost.md §3.
   - A TIME_BAR bar must pass the on-chain sanity band: not trivially
     passable by an all-DNF car, and not physically impossible.
   - Posters pick bars from the calibration sim
     (`test/CalibrateTrialSim.t.sol`, run in the sims profile).
5. Owner flags to clear before opening IG challenges publicly: see
   inverted-ghost.md §7 (fee farming with no cap and no deadline, locked
   pots, the scoredAttempts default, and the dailies payout formula).
