# Q-Racing / Pocket GP — Mainnet Deploy Runbook

Production deploy procedure for `script/DeployMainnet.s.sol` (Ethereum mainnet,
chain-id 1) and the post-deploy registration scripts. **Re-measured 2026-10-03**
by a real `forge script` simulation AND broadcast of the whole sequence
(DeployMainnet -> RegisterWorlds -> RegisterStarters -> RegisterDailies) against
a local anvil (chain 31337, **EIP-170 enforced** — the default code-size limit —
and **30M-gas blocks**) with a stub CDT (18 dec, `test/StubERC20.sol`) and a stub
USDC (6 dec, `src/MockUSDC.sol`). Every number below is from those broadcast
receipts, not an estimate. ETH priced at **$2,430** throughout.

> **2026-10-03 (audit-fixes lane, research/design-vs-implementation.md items 1,
> 7, 9, 15):** `FieldGate` is new in the stack and `WagerEscrow` now takes it
> (and is deployed after CommunityCampaign); `RegisterDailies.s.sol` is the new
> last registration step (daily mazes, daily ghosts, rewards, wager ghosts);
> Breeding accepts NN parents. Fees are USDC (6 dec) into the Treasury; CDT is
> only a community / Inverted Ghost fee asset.

> **Simulation-only until the real deploy.** Run every script WITHOUT
> `--broadcast` first (a dry-run against a fork/anvil). Only add `--broadcast`
> when you actually intend to deploy to mainnet.

---

## 0. Ownership model — READ FIRST

These contracts do **not** use OpenZeppelin `Ownable`/`Ownable2Step`. Every owned
contract sets `owner = msg.sender` in its constructor; almost none expose a
`transferOwnership` (WagerEscrow's single-step one is the exception), so
ownership is **fixed at deploy**. `FieldGate` has **no owner at all** (four
immutable sources, no setters). Treasury's owner and CommunityCampaign's
deployer are immutable; the BrainStore's owner is the engine deployer.

Consequence: the **only** way for `OWNER` to own the stack is to **broadcast the
deploy script from the `OWNER` key**. The script enforces `msg.sender == OWNER`
up front and re-verifies `owner() == OWNER` on 16 owned contracts (incl.
BrainStore, Treasury, WagerEscrow, CommunityCampaign.deployer) at the end, plus
every hook / SET-ONCE link / engine-caller grant / the escrow's fielding gate
(`_assertWired`), reverting otherwise. The registration scripts must be
broadcast from the same key (they call owner-gated functions). If `OWNER` is a
multisig, broadcast via a signing flow that lets the multisig be the sender.

---

## 1. Deploy

### Required env vars

| Var | Meaning | Source |
| --- | --- | --- |
| `CDT` | Real 18-decimal CDT token (InvertedGhost / CommunityLoops fee asset only) | **confirm with team** — the mainnet MembraneToken CDT |
| `USDC` | Real 6-decimal USDC (every q-racing fee: hatch 3, Genesis 3, bud 1, breed 2 USDC) | **confirm with team** — canonical mainnet USDC |
| `OWNER` | Final owner = the broadcasting key | **confirm with team** — the protocol multisig |
| `REV_DISTRIBUTOR` | OPTIONAL. WorldRegistry's retained immutable, read/paid by nothing (the escrow rake is creators-only). Unset => the q-racing Treasury | — |
| `MANIFEST` | OPTIONAL manifest path, default `./ui/deployment.mainnet.json` (must be under the repo: fs_permissions) | — |

Guard rails in `run()` revert early if `CDT`, `USDC` or `OWNER` is zero
(`CDTUnset` / `USDCUnset` / `OwnerUnset`), if `msg.sender != OWNER`, if
`CDT.decimals() != 18` or `USDC.decimals() != 6` (`BadDecimals`), or if either
token omits `decimals()` (`NoDecimals`). After the broadcast it asserts the
library links, `rulesModule(1) == QRulesV1`, `brainStore.writers(engine)`,
`_assertWired()` and the 16 owners.

**Deliberately NOT set at deploy:** `treasury.setSink(...)` — the Membrane
Transmuter is not live. Post-deploy (SET-ONCE, OWNER): deploy
`TransmuterSenioritySink(transmuter, usdc, treasury)` (untranched global senior)
and call `treasury.setSink(adapter)`. Until then USDC fees accrue in the Treasury.

### Deploy order (what `script/DeployStack.sol::_deployStack` does)

Deploy.s.sol (local) and DeployMainnet.s.sol run this ONE routine, so the stack
and its wiring cannot drift.

1. **Linked libraries** (forge deploys them from the deploy key through the
   CREATE2 deployer before anything that links them; all 7 are in the manifest
   or the broadcast file): `QRaceRunner`, `QRulesV1`, `QRulesV1Duel`,
   `BrainLearner`, `QRaceCkpt` (the engine's race path), `CurriculumLib`
   (WorldCampaign's probe / Trial pools and tile guard) and **`WorldFamilyGen`
   (its `generate` is a public library function; it MUST exist before
   `WorldDailyMaze` and `FamilyTracks`, which link it — forge orders this
   itself)**.
2. `TrackManager` -> `QRaceEngine(tm)` (creates the permanent `BrainStore`,
   owner = deployer, writer = engine; registers QRulesV1 as rules v1) ->
   `Treasury(usdc)` -> `PocketGP(engine, tm, usdc)` + setTreasury -> `Bytes` ->
   `PetNFT` -> `WorldCampaign(engine, petNFT, usdc, treasury)` ->
   `MirrorChapter` -> `WorldLoops` (+ Treasury recorder hook, both SET-ONCE) ->
   `PetLens` -> `Standings` -> `DailyMaze` -> `Workshop` -> `WorldRegistry` ->
   `Wagers` -> `GhostPack` -> `Tournament` -> `Breeding(usdc, treasury)` ->
   `Genesis(engine, game, usdc, treasury)` + `game.setGenesis` ->
   `CommunityCampaign` -> **`FieldGate(PocketGP, PetLens, WorldCampaign,
   CommunityCampaign)` -> `WagerEscrow(engine, bytes, workshop, worldRegistry,
   fieldGate)`** -> `InvertedGhost` (BRAIN kind on) -> `CommunityLoops`
   (+ both CommunityCampaign hooks, SET-ONCE) -> `WorldDailyMaze` (rollers:
   WorldLoops, CommunityLoops) -> `FamilyTracks` -> 11 tracks + 5 tiers +
   the duel track.
3. Engine-caller grants for every racing contract, BYTES minter grants for
   every BYTES mover, TrackManager author grants (DailyMaze, Workshop,
   WorldDailyMaze, FamilyTracks). `_assertWired` checks all of it.

### Forge broadcast flags

`vm.startBroadcast()` takes no key — supply it via the CLI:

```bash
export CDT=0x…              # confirm with team (18 dec)
export USDC=0x…             # confirm with team (6 dec)
export OWNER=0x…            # confirm with team — MUST equal the broadcasting key

# Dry-run FIRST (no --broadcast):
forge script script/DeployMainnet.s.sol --rpc-url "$MAINNET_RPC_URL" -vvv

# Real deploy (hardware wallet example):
forge script script/DeployMainnet.s.sol \
  --rpc-url "$MAINNET_RPC_URL" \
  --ledger --sender "$OWNER" \
  --broadcast --slow --verify --etherscan-api-key "$ETHERSCAN_API_KEY" -vvv
```

(`--account`, `--ledger`, `--trezor`, or `--private-key` all work — whatever makes
the OWNER key the sender.)

### Gas and cost (broadcast receipts, 2026-10-04 integration rehearsal, re-run after the ghosts-dailies + w4-trial-gas-v2 merges)

| Script | Txs | Gas | Largest tx | @0.2 gwei | @0.5 gwei | @2 gwei |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| DeployMainnet | 94 | 100,848,489 | 7,845,323 (QRaceEngine CREATE) | 0.020170 ETH $49.01 | 0.050424 ETH $122.53 | 0.201697 ETH $490.12 |
| RegisterWorlds | 275 | 302,774,501 | 22,409,896 (W2 setTrialPool) | 0.060555 ETH $147.15 | 0.151387 ETH $367.87 | 0.605549 ETH $1,471.48 |
| RegisterStarters | 10 | 8,293,980 | 2,202,455 | 0.001659 ETH $4.03 | 0.004147 ETH $10.08 | 0.016588 ETH $40.31 |
| RegisterDailies | 41 | 18,762,758 | 2,397,968 | 0.003753 ETH $9.12 | 0.009381 ETH $22.80 | 0.037526 ETH $91.19 |
| **Total** | **420** | **430,679,728** | | **0.086136 ETH $209.31** | **0.215340 ETH $523.28** | **0.861359 ETH $2,093.10** |

(Arithmetic: `gas * gwei * 1e-9` ETH, `* 2430` USD. RegisterDailies +6 txs: the per-world `setDailyTarget` of the ghosts-dailies lane. The optional ghost-only re-import RegisterGhosts.s.sol, run after it in the rehearsal: 19 txs, 8,113,049 gas, none failed.) Re-measured 2026-10-04 on the
merged tree (verb-learning + W5 / W6 flow + audit fixes): RegisterWorlds grew
by 6 txs / 14.7M gas (the W5 / W6 flow lessons, probe pools and pooled Trials;
W5 setCurriculum 1.39M + setTrialPool 1.66M, W6 0.71M + 1.38M), FamilyTracks'
CREATE by 0.45M (it inlines the W5 / W6 FlowTracks kinds), WorldFamilyGen's by
1.28M. Re-run after merging lane w5w6-flow-v2 (W5 ships three rungs, DSLOW,
DLANE, DTRIAL; campaign-trials.md §25): RegisterWorlds +9 txs / +12.9M gas
(the DTRIAL rung lesson and its 8-draw probe pool; the largest tx is still
W2 setTrialPool at 22.4M), WorldCampaign's CREATE +9,154
(the restored `pool.length != 0` check). Fund the deployer with at
least this plus headroom. Rival training is separate and much larger (§2).

**30M-gas chains: run RegisterWorlds with `--gas-estimate-multiplier 115`.**
W2's `setTrialPool` (16 pooled Trial draws, each tile-checked on chain) uses
22.4M gas but estimates 25.2M; forge's default 130% multiplier asks for a
32.8M gas limit, which a 30M block refuses (`intrinsic gas too high`; measured
on the first rehearsal, which stopped after 91 of 260 txs). At 115% the limit
is 29.0M. The script is NOT idempotent after a partial run (the gated-world
setters are SET-ONCE): if it stops part-way on a real chain, the worlds it
registered must be abandoned (new world ids) — rehearse first.

DeployMainnet breakdown: libraries 19,583,152 (QRulesV1 5,271,906; WorldFamilyGen
4,694,263; QRaceRunner 4,293,068; BrainLearner 2,429,320; QRaceCkpt 999,161;
QRulesV1Duel 973,444; CurriculumLib 921,990) + contract CREATEs 69,232,768 +
wiring / track / tier calls 11,260,614.

| Contract CREATE | Gas |
| --- | ---: |
| TrackManager | 1,673,154 |
| QRaceEngine (+ creates BrainStore) | 7,844,385 |
| Treasury | 867,652 |
| PocketGP | 5,690,429 |
| Bytes | 456,503 |
| PetNFT | 650,252 |
| WorldCampaign | 5,299,799 |
| MirrorChapter | 1,611,022 |
| WorldLoops | 3,944,907 |
| PetLens | 1,018,226 |
| Standings | 508,597 |
| DailyMaze | 1,687,477 |
| Workshop | 2,567,800 |
| WorldRegistry | 4,349,545 |
| Wagers | 2,183,808 |
| GhostPack | 1,156,175 |
| Tournament | 1,586,604 |
| Breeding | 850,440 |
| Genesis | 562,523 |
| CommunityCampaign | 4,878,028 |
| FieldGate | 403,617 |
| WagerEscrow | 5,302,176 |
| InvertedGhost | 3,638,876 |
| CommunityLoops | 4,875,467 |
| WorldDailyMaze | 2,714,389 |
| FamilyTracks | 2,920,059 |
| **CREATE subtotal** | **69,241,910** |

### Runtime sizes (deployed code on the rehearsal chain; EIP-170 limit 24,576)

Tightest: **WorldCampaign 24,167 (409 B headroom; 24,125 before the
w5w6-flow-v2 merge), PocketGP 24,164 (412),
WagerEscrow 24,089 (487), QRulesV1 24,086 (490)**, BrainStore 23,510 (1,066),
CommunityCampaign 22,223, CommunityLoops 22,206, WorldFamilyGen (library)
21,417, WorldRegistry 19,869, QRaceRunner 19,570, WorldLoops 17,903,
InvertedGhost 16,472, FamilyTracks 13,251, WorldDailyMaze 12,197, Workshop
11,617, QRaceEngine 11,466, BrainLearner 10,974, Wagers 9,754, DailyMaze
7,447, TrackManager 7,389, MirrorChapter 7,101, Tournament 6,981, GhostPack
4,579, QRaceCkpt 4,368, QRulesV1Duel 4,247, PetLens 4,231, CurriculumLib
4,012, Treasury 3,764, Breeding 3,672, PetNFT 2,754, Genesis 2,201, Standings
2,003, Bytes 1,861, FieldGate 1,609 (2026-10-04 rehearsal of the merged tree:
QRulesV1 +156 for HARVEST WORK DONE, WorldCampaign -40, BrainLearner +68 for
the verb-learning return pass, WorldFamilyGen +5,899 and FamilyTracks +2,099
for the W5 / W6 flow kinds). Every contract fits; the anvil enforced the limit on every CREATE.
After the ghosts-dailies and w4-trial-gas-v2 merges (2026-10-04, artifacts of the
rehearsed build): QRulesV1 24,069 (-17, shared forward kernel), QRaceRunner
20,373 (+803, TileScan prologue), BrainStore 23,514, WorldLoops 19,674 (+1,771,
solo daily targets), WorldFamilyGen 21,840 (+423, SDAILY / DMIX2); WorldCampaign
24,167 is still the tightest (409 B). The anvil enforced EIP-170 on every CREATE.
Lane rulings-1004 (2026-10-04: the gas-opt merge + owner rulings a/b/c),
rehearsed on the same EIP-170 anvil: DeployMainnet 95 txs / 103.0M,
RegisterWorlds 287 / 303.6M (max 22.4M), RegisterStarters 10 / 8.3M,
RegisterDailies 37 / 18.2M, RegisterGhosts 19 / 8.1M, every tx succeeded.
Sizes moved: WorldLoops 17,411 (-2,263, the trial-track wager retired),
WorldRegistry 22,019 (+2,150, the atomic gate arming), CommunityCampaign
22,756 (+533), WorldDailyMaze 13,114 (+917, the settle-time keyed draw);
WorldCampaign 24,167 and WagerEscrow 24,089 unchanged (tightest).

### Local rehearsal (reproduce every number above)

```bash
anvil --port 8561 --gas-limit 30000000          # EIP-170 enforced (no --code-size-limit)
KEY=<anvil account 0 key>; OWNER=0xf39F…2266; RPC=http://127.0.0.1:8561
CDT=$(forge create test/StubERC20.sol:StubERC20 --rpc-url $RPC --private-key $KEY --broadcast --constructor-args "CDT stub" CDT 18 | awk '/Deployed to:/{print $3}')
USDC=$(forge create src/MockUSDC.sol:MockUSDC --rpc-url $RPC --private-key $KEY --broadcast | awk '/Deployed to:/{print $3}')
CDT=$CDT USDC=$USDC OWNER=$OWNER MANIFEST=./cache/deploy-mainnet-sim.json \
  forge script script/DeployMainnet.s.sol:DeployMainnet --rpc-url $RPC --private-key $KEY --broadcast --slow
# then, addresses from ./cache/deploy-mainnet-sim.json:
TRACK_MANAGER=… WORLD_CAMPAIGN=… WAGER_ESCROW=… forge script script/RegisterWorlds.s.sol:RegisterWorlds \
  --rpc-url $RPC --private-key $KEY --broadcast --slow --gas-estimate-multiplier 115
ENGINE=… GENESIS=… forge script script/RegisterStarters.s.sol:RegisterStarters --rpc-url $RPC --private-key $KEY --broadcast --slow
ENGINE=… WORLD_LOOPS=… forge script script/RegisterDailies.s.sol:RegisterDailies --rpc-url $RPC --private-key $KEY --broadcast --slow
```

Use a `MANIFEST` under `./cache/` for rehearsals so `ui/deployment.json` (the
local UI's manifest, written by Deploy.s.sol) is never touched; gas comes from
`broadcast/<Script>/31337/run-latest.json` (gitignored).

### Etherscan verification

Use `--verify` inline (above) so forge verifies each contract, or verify
manually afterward. Verify the 7 libraries first (no constructor args), then
pass links with `--libraries <path>:<Name>:<addr>`:
- QRaceEngine: QRaceRunner, QRulesV1Duel, plus BrainLearner and QRulesV1 in
  its initcode; QRaceRunner: QRaceCkpt; QRulesV1: QRulesV1Duel; BrainStore:
  BrainLearner; WorldCampaign: CurriculumLib; WorldDailyMaze and FamilyTracks:
  WorldFamilyGen.
- The engine CREATES the BrainStore in its constructor: verify it at
  `engine.brainStore()` with constructor args `(address owner, address engine)`.

Constructor args, exactly as `script/DeployStack.sol` passes them:

```text
TrackManager()                                  QRaceEngine(trackManager)
Treasury(usdc)                                  PocketGP(engine, trackManager, usdc)
Bytes(game)                                     PetNFT(game)
WorldCampaign(engine, petNFT, usdc, treasury)   MirrorChapter(engine, worldCampaign)
WorldLoops(engine, worldCampaign, bytes)        PetLens(game, petNFT)
Standings()                                     DailyMaze(trackManager)
Workshop(trackManager, engine, game, bytes, petLens)
WorldRegistry(workshop, cdt, revDistributor|treasury)
Wagers(engine, bytes, game, petLens)            GhostPack(engine)
Tournament(bytes, wagers, game, petLens)        Breeding(petNFT, game, engine, bytes, usdc, treasury)
Genesis(engine, game, usdc, treasury)           CommunityCampaign(engine, worldRegistry, petNFT, worldCampaign)
FieldGate(game, petLens, worldCampaign, communityCampaign)
WagerEscrow(engine, bytes, workshop, worldRegistry, fieldGate)
InvertedGhost(engine, worldRegistry, workshop, trackManager, petNFT, communityCampaign, worldCampaign, cdt, bytes, true)
CommunityLoops(engine, worldRegistry, communityCampaign, cdt, bytes)
WorldDailyMaze(trackManager)                    FamilyTracks(trackManager)
```

---

## 2. Rival training cost

Rival training is **deliberately excluded from the deploy script** — it is too
large for one broadcast — and runs post-deploy via **`scripts/train-rivals.sh`**
in small, resumable `cast send` batches (BATCH=10 races/tx):

```bash
RPC="$MAINNET_RPC_URL" SENDER="$OWNER" scripts/train-rivals.sh
```

The script sums to **5,280 races** (`BUDGETS`):

| Tier | Slot budgets | Races |
| --- | --- | ---: |
| rookie | 96 / 160 / 224 | 480 |
| street | 144 / 240 / 336 | 720 |
| pro | 192 / 320 / 448 | 960 |
| qmgoo | 288 / 480 / 672 | 1,440 |
| qmfork15 | 336 / 560 / 784 | 1,680 |
| **Total** | | **5,280** |

Measured (2026-09-28, `cast estimate` of a 10-race `trainRival` batch): tier 0
≈ 2.76M, tier 2 ≈ 1.93M, tier 4 ≈ 2.87M gas/race; blended ≈ 2.5M, conservative
3.0M. Total ≈ 13.2B gas (15.84B conservative). 2026-10-04: the gas-opt
merge cut a W1 TABULAR training race 3.56M -> 2.58M (x0.72, GasProfileSim;
research/gas-optimization.md §5.3) — the table below is the pre-merge bill,
an upper bound; re-run the `cast estimate` before launch:

| Gas price | @2.5M/race (13.2B gas) | @3.0M/race (15.84B gas) |
| --- | --- | --- |
| 0.2 gwei | 2.64 ETH → $6,415 | 3.168 ETH → $7,698 |
| 0.5 gwei | 6.60 ETH → $16,038 | 7.92 ETH → $19,246 |
| 2 gwei | 26.4 ETH → $64,152 | 31.68 ETH → $76,982 |

**A five-figure line item at 0.5 gwei and above.** Mitigations: (a) smaller
per-slot budgets at launch (training is additive / resumable); (b) stagger
over low-fee windows (`ui/.rivals-progress/` records each finished slot);
(c) launch tiers progressively (rookie + street = 1,200 races ≈ $3-3.7k at
0.5 gwei).

### Brain import exists (corrects the pre-2026-10-03 "no import shortcut")

An engine CALLER can write a brain directly: `engine.setBrainKind(carId, kind,
seed)` + `engine.setNNBrainWeights(carId, words)` (BrainStore.setNNBrainWeights;
NN kinds only, `words.length` must equal the kind's packed size). The deploy key
self-grants caller rights (`engine.setCaller(owner, true)`) and
RegisterStarters / RegisterDailies use exactly this to import the Genesis
founder lines and the daily ghosts. Tier rivals today are TABULAR brains trained
by `trainRival`; replacing them with imported NN rivals would cut the bill above
to a few txs per rival, but rival difficulty has only been measured for the
trained tabular rivals — measure first (owner flag).

---

## 3. Post-deploy

### Steps, in order (same deploy key)

1. **`RegisterWorlds.s.sol`** — env `TRACK_MANAGER`, `WORLD_CAMPAIGN`,
   `WAGER_ESCROW` (+ optional `WORLD_LOOPS`; `MIRROR_CHAPTER` is accepted and
   ignored). Gated W1-W5, the three 8-pet venue presets, W6 Farm (W5 / W6 on
   the W1 flow convention since 2026-10-03: FlowTracks lessons, pooled
   EVENT_COUNT Trials, W1 sources + retention; research/campaign-trials.md
   §23-§24). **`--gas-estimate-multiplier 115`** on a 30M-gas chain (§1).
2. **`RegisterStarters.s.sol`** — env `ENGINE`, `GENESIS`. Imports the three
   NN founder lines from `script/data/genesis-stars.json` (setBrainKind +
   setNNBrainWeights into 0x57A00001..3) and points Genesis at them.
3. **`RegisterDailies.s.sol`** — env `ENGINE`, `WORLD_LOOPS` (+ optional
   `WORLD_IDS` "1,2,3,4,5,6", `DAILY_REWARDS` "40,40,40,40,40,40",
   `GHOST_CAR_BASE`). Per W1-W6: the family-draw daily maze, the certified NN
   daily ghost from `script/data/daily-ghosts.json` (0x6D6C0001..6),
   `registerDaily(world, reward, true)` (also the max stake of the daily
   ghost wager — the only ghost wager since 2026-10-04: the trial-track
   wager is retired, and the daily wager's track is drawn at settle).
   Supersedes `RegisterGhosts.s.sol` (kept as a ghost-only re-import). OWNER
   FLAG: 40 BYTES is the uncalibrated default. OWNER FLAG (2026-10-04 integration): the W5 / W6 daily
   ghosts in daily-ghosts.json were picked on the pre-flow W5 / W6 daily
   families; the families are now the flow DTRIAL / FTRIAL draws (44 ticks).
   Re-pick them (research/campaign-trials.md §24.5 flag 6) and re-run this
   step (it overwrites) before go-live.
4. `scripts/train-rivals.sh` (§2).
5. `DailyMaze.rollDailyMaze()` once (permissionless; the first caller each day
   pays the maze generation), and `worldLoops.rollDaily(w)` for W1-W6 if you
   want day one's campaign mazes pre-rolled.
6. Later, once the Transmuter is live: `TransmuterSenioritySink` +
   `treasury.setSink` (SET-ONCE).
7. Optional rules-module extensions (research/rules-modules.md §4a): a v2
   learner / kind codec registered by the BrainStore owner (`setLearner` /
   `setKindOps`, SET-ONCE) — no redeploy.

### Post-deploy checks (all held on the 2026-10-03 rehearsal)

```bash
# owners: every one == $OWNER (16 asserted by the script)
for c in trackManager engine treasury game ghostPack worldCampaign mirrorChapter worldLoops worldDailyMaze genesis tournament standings wagers wagerEscrow; do cast call <$c> 'owner()(address)'; done
cast call <brainStore> 'owner()(address)'; cast call <communityCampaign> 'deployer()(address)'
# wiring
cast call <wagerEscrow> 'gate()(address)'                 # == fieldGate (manifest key "fieldGate")
cast call <engine> 'rulesModule(uint16)(address)' 1       # == qRulesV1
cast call <treasury> 'sink()(address)'                    # == 0 until the Transmuter
cast call <genesis> 'linesSet()(uint8)'                   # == 3 after RegisterStarters
cast call <worldCampaign> 'worldCount()(uint32)'          # == 6 after RegisterWorlds
# per world w = 1..6 after RegisterDailies
cast call <worldLoops> 'dailyLive(uint32)(bool)' $w       # true
cast call <worldLoops> 'dailyReward(uint32)(uint256)' $w  # 40 (or DAILY_REWARDS)
cast call <worldLoops> 'dailyGhostOf(uint32)(uint256)' $w # 0x6D6C0000 + w
cast call <worldLoops> 'worldGhostLive(uint32)(bool)' $w  # true for 1-4, false for 5-6
# code size of every manifest address: cast code <addr> | wc -c  (<= 2*24576+2)
```

Ownership checklist (re-verify on chain even though the script asserts it):

- [ ] `TrackManager / QRaceEngine / PocketGP / GhostPack / Tournament / Standings / Wagers .owner() == OWNER`
- [ ] `WorldCampaign / MirrorChapter / WorldLoops / WorldDailyMaze / Genesis / Treasury / WagerEscrow .owner() == OWNER`
- [ ] `BrainStore.owner() == OWNER`, `BrainStore.writers(engine)`, `engine.rulesModule(1) == QRulesV1`
- [ ] `CommunityCampaign.deployer() == OWNER`; `invertedGhost()` / `loops()` set
- [ ] `WagerEscrow.gate() == FieldGate`; FieldGate's `game / lens / campaign / community` are this stack's PocketGP / PetLens / WorldCampaign / CommunityCampaign
- [ ] `PocketGP.treasury() == Treasury`, `PocketGP.genesis() == Genesis`
- [ ] `Treasury.recorder() == WorldLoops`, `WorldLoops.treasury() == Treasury`, `Treasury.sink() == 0` (until the Transmuter)
- [ ] `Treasury.usdc() == USDC` (6 decimals)

### App-side address sync

The app repo (`membrane-app`) syncs addresses via `scripts/sync-addresses.ts`,
which reads `q-racing/ui/deployment.json` (+ `ui/dex.json`) and writes
`config/evm/addresses.json` (today only a `31337` section). The mainnet script
writes `ui/deployment.mainnet.json`: copy it to `deployment.json` before
syncing, or point the sync at it, then `pnpm sync-addresses 1` (with
`MEMBRANE_SOLIDITY_PATH` set). The manifest gained `fieldGate` (2026-10-03;
additive). *(Read-only here — do not edit membrane-app as part of this deploy.)*

### Payments note (supersedes the CDT-fee DEX note)

Every core fee (hatch, Genesis starter, bud, breed) is **USDC** paid by
`transferFrom` to the Treasury (owner ruling 2026-09-27), so no DEX route is
needed for them. CDT remains only a fee ASSET a community / Inverted Ghost
creator may choose (InvertedGhost, CommunityLoops). If the app offers
pay-in-ETH/USDC for those CDT-denominated fees, it still needs a CDT pool or an
aggregator adapter behind `membrane-app/lib/payments/quotes.ts`.

### Rollback stance — none

These contracts are **immutable and unpausable** (no proxy/upgrade pattern —
the only `delegatecall`s dispatch into the linked libraries and registered
rules / learner / kind modules — no `pause`, no `selfdestruct`, no
initializer), and
ownership cannot be transferred (§0). **A bad deploy cannot be fixed in place**:
redeploy the full stack fresh and re-point the app config. The gated-world
setters (setCurriculum / setTrialPool / setBrainSpec / setRetention) are
SET-ONCE, so a bad RegisterWorlds run means registering fresh worlds. Treat the
rehearsal and the guard rails as the last line of defense.
