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
5. mintStarter opens (3 CDT; every budding 1 CDT; Trials free).

## Hard invariants (enforced in code, verify in prod once)

- Certified buds can never train (PetGraduated/BudIsCertified guards).
- Trial tracks are never rungs (registration revert).
- Trial bar 650 (grind-proof, finding #32); venturi world 600.
- Bud carIds keccak-derived — disjoint from PetNFT ids, GHOST_BASE,
  rival ids (the engine id space is GLOBAL across caller contracts).

## Known-open before go-live

- PocketGP <-> WorldCampaign interplay: starter pets live in PocketGP
  (tiers, dailies); WorldCampaign assumes pets exist. The genesis
  ceremony + who calls budFromPet-eligible worlds needs a product
  decision (owner).
- W1 curriculum content in RegisterWorlds is the RESEARCH ladder
  (M0-M3 + M4 tracks); the M5 flash-card stage (quality-gated) is not
  yet registered content — it needs its own rung mechanics in the
  product layer (finding #26).
- Economy: mint fee on budding (owner ruling recorded), Trial stays
  free; staking costs undecided.
- 8-pet venues: GOOWEAVE/BOOSTGLIDE/PAIRMERGE authored + measured
  (finding #31) but not registered as venue content; PAIRMERGE
  requires venue maxTicks=60.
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
2. REV_DISTRIBUTOR env var: the creatorless rake share (and the whole
   rake for base/protocol content) is minted in BYTES to this address.
   Point it at the protocol RevenueDistributor. LAUNCH GATE: the rake is
   BYTES; a RevenueDistributor that expects CDT will simply accumulate
   BYTES it does not process — decide before launch whether to (a) point
   the escrow's revDistributor at a BYTES-aware sink/treasury, or (b)
   ship a BYTES->protocol conversion. Until then the BYTES-to-rev routing
   still achieves the SINK semantics (BYTES leave player circulation).
3. Interface dependency: the escrow reads WorldRegistry.worldSpec
   (first return = creator) and Workshop.publisherOf(trackId).
   VERIFIED 2026-09-06 at the step-4 landing: the registerModeWorld
   WorldRegistry keeps `creator` as worldSpec's FIRST return value
   (WorldRegistry.sol worldSpec views) — the escrow's
   IWorldRegistryView truncated decode stays sound. publisherOf is an
   O(entries) scan; fine at propose/create frequency (Workshop already
   flags the O(1) mapping as its v2 optimization).
4. rakeBps: DEFAULT 300 (3%), owner-tunable up to the code cap 1000
   (10%). Owner sets the live value post-deploy (volume-tunable per the
   ruling); no other escrow parameter is owner-controllable and the
   owner can never touch escrowed stakes.
5. v1 scope reminders (not blockers): no PetNFT ownership/health/
   scoutable gate on the fielded car (clone race is non-destructive;
   graft the Wagers consent gate later if wanted); tournament fields cap
   at 8 (engine car limit); mode wagers (deathmatch/harvest) work today
   but recommend racing-first at launch until mode measurement history
   accumulates (matches the WorldRegistry step-4 note 3).
