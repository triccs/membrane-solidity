# Campaign Launch Runbook (assembled 2026-09-04)

Every gate recorded across the session's memos, in execution order.
Update as items close; this is the one list to check before the
campaign goes live.

## Deploy sequence (operational, needs the live deploy key)

1. Deploy.s.sol / DeployMainnet.s.sol — WorldCampaign deploys + is
   engine-caller-registered automatically (committed wiring; mainnet
   script asserts ownership post-deploy).
2. RegisterWorlds.s.sol — `WORLD_CAMPAIGN=<addr> TRACK_MANAGER=<addr>
   forge script script/RegisterWorlds.s.sol:RegisterWorlds --rpc-url
   <rpc> --broadcast` FROM THE DEPLOY KEY (addTrack is
   authoring-gated, registerWorld owner-gated, both fixed at
   construction — no transfer functions exist). Registers W1 Movement
   (11 rungs, rootable, live 650 bar) + W2 Venturi (4 rungs, 600 bar).
3. Genesis stock: mint starter pets as CLONES OF CERTIFIED STOCK ONLY
   (finding #22: a memorizer root cannot bootstrap a tree — 0/9
   frozen, 0/6 raised). The genesis ceremony needs at least one
   certified star brain written on-chain and budded per player.
   OPEN: which contract mints starters + runs the clone op at scale.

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
