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
   MEASURED). From the deploy key.
3. RegisterStarters.s.sol — imports the three founders from
   script/data/genesis-stars.json (ladder sprinter / ring ace /
   balanced) via setNNBrainWeights -> Genesis.setStarterLine. NOTE:
   the engine owner must SELF-REGISTER as an engine caller inside the
   broadcast (owner != caller). Re-runnable.
4. WorldLoops follow-ons (documented in RegisterWorlds.s.sol tail):
   registerDaily(worldId, rewardBytes) + registerWorldGhost(worldId,
   certifiedGhostCarId) per world — economics + ghost stock are owner
   judgment (ghost brains minted like starter lines).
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
  board, tree view, policy heatmap); demo/engine.js JS twin does not
  mirror NN brains (and now kind 3).
- P3: S1 shipped (crates); S2 building (kind 3 + SHOOT/JUMP + mask +
  PROMOTE); S3 = W3/W4 content (w3-shooting-world.md drafted).
- Sensors/conformance: q-racing is q-racing-scoped — none of the
  membrane-core protocol gates apply, but the repo-level CI (default
  suite incl. replay-hash) is the regression bar for every commit.
