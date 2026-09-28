# Q-Racing / Pocket GP — Mainnet Deploy Runbook

Production deploy procedure for `script/DeployMainnet.s.sol` (Ethereum mainnet,
chain-id 1). All gas numbers below come from a real `forge script` simulation
AND broadcast against local anvil (chain 31337, **EIP-170 enforced** — default
code-size limit, 30M-gas blocks) with stub CDT (18 dec) and stub USDC (6 dec)
— not estimates. Re-measured 2026-09-28. ETH priced at **$2,430** throughout.

> **2026-09-28:** DeployMainnet and Deploy.s.sol now run ONE shared routine,
> `script/DeployStack.sol::_deployStack` (identical stack + wiring; only the
> token sources, guard rails and test funding differ). GhostChallenge is
> RETIRED (not deployed). New in the stack: Treasury (USDC), CommunityCampaign,
> InvertedGhost, CommunityLoops. All fees are USDC (6 dec) into the Treasury.

> **Simulation-only until the real deploy.** `DeployMainnet.s.sol` is designed to
> be run WITHOUT `--broadcast` first (a dry-run against a fork/anvil). Only add
> `--broadcast` when you actually intend to deploy to mainnet.

---

## 0. Ownership model — READ FIRST

These contracts do **not** use OpenZeppelin `Ownable`/`Ownable2Step`. Every owned
contract (`TrackManager`, `QRaceEngine`, `PocketGP`, `GhostPack`, `Tournament`,
`Standings`, `Wagers`) sets `owner = msg.sender` in its constructor and exposes
**no** `transferOwnership`/`setOwner` — ownership is **fixed at deploy and cannot
be moved**. (Verified: `grep -rniE 'transferOwner|setOwner' src/*.sol` → none;
each owner is a plain `address public owner` set once in the constructor.)

Consequence: the **only** way for `OWNER` to own the stack is to **broadcast this
script from the `OWNER` key**. The script enforces `msg.sender == OWNER` up front
and re-verifies `owner() == OWNER` on all 16 owned contracts (incl. BrainStore,
Treasury, WagerEscrow, CommunityCampaign.deployer) at the end, plus every hook /
SET-ONCE link / engine-caller grant (`_assertWired`), reverting otherwise. If `OWNER` is a multisig, broadcast via a signing flow that
lets the multisig be the transaction sender.

---

## 1. Pre-flight

### Required env vars

| Var | Meaning | Source |
| --- | --- | --- |
| `CDT` | Real 18-decimal CDT token address (InvertedGhost / CommunityLoops fee asset) | **confirm with team** — the mainnet MembraneToken CDT |
| `USDC` | Real 6-decimal USDC address (every q-racing fee: hatch 3, Genesis 3, bud 1, breed 2 USDC) | **confirm with team** — canonical mainnet USDC |
| `OWNER` | Final owner = the broadcasting key | **confirm with team** — the protocol multisig |
| `REV_DISTRIBUTOR` | OPTIONAL. Only WorldRegistry's retained immutable, which nothing reads or pays any more (WagerEscrow's rake is creators-only). Unset => the q-racing Treasury | — |
| `MANIFEST` | OPTIONAL manifest path, default `./ui/deployment.mainnet.json` (must be under the repo: fs_permissions) | — |

Guard rails in `run()` revert early if `CDT`, `USDC` or `OWNER` is zero
(`CDTUnset` / `USDCUnset` / `OwnerUnset`), if `msg.sender != OWNER`, if
`CDT.decimals() != 18` or `USDC.decimals() != 6` (`BadDecimals`), or if either
token omits `decimals()` (`NoDecimals`). After the broadcast it asserts the
library links, `rulesModule(1) == QRulesV1`, `brainStore.writers(engine)`,
`_assertWired()` (Treasury recorder <-> WorldLoops, `treasury.sink` UNSET,
`game.treasury`, `game.genesis`, both CommunityCampaign hooks, every engine
caller) and the 16 owners.

**Deliberately NOT set at deploy:** `treasury.setSink(...)` — the Membrane
Transmuter is not live. Post-deploy (SET-ONCE, OWNER): deploy
`TransmuterSenioritySink(transmuter, usdc, treasury, onboardedTrancheAssets[])`
and call `treasury.setSink(adapter)`. Until then USDC fees simply accrue in the
Treasury.

### Forge broadcast flags

The script uses `vm.startBroadcast()` with no key argument — the deployer key is
injected by the CLI. Supply it one of the standard ways:

```bash
export CDT=0x…              # confirm with team (18 dec)
export USDC=0x…             # confirm with team (6 dec)
export OWNER=0x…            # confirm with team — MUST equal the broadcasting key

# Dry-run FIRST (no --broadcast):
forge script script/DeployMainnet.s.sol \
  --rpc-url "$MAINNET_RPC_URL" -vvv

# Real deploy (hardware wallet example):
forge script script/DeployMainnet.s.sol \
  --rpc-url "$MAINNET_RPC_URL" \
  --ledger --sender "$OWNER" \
  --broadcast --verify --etherscan-api-key "$ETHERSCAN_API_KEY" -vvv
```

(`--account`, `--ledger`, `--trezor`, or `--private-key` all work — whatever makes
the OWNER key the sender.)

### Deployer funding estimate

**Total deploy gas (broadcast, 2026-09-28): 76,544,138** over 82 txs (5
library CREATE2s + 24 contract CREATEs + 53 wiring/track/tier calls); the
largest single tx is the engine CREATE at 7,194,451 (well under a 30M block).
Fund the deployer with at least this much headroom:

| Gas price | Arithmetic (`gas * gwei * 1e-9 * 2430`) | ETH | USD |
| --- | --- | --- | --- |
| 0.2 gwei | `76,544,138 * 0.2 * 1e-9 = 0.015309 ETH` | 0.015309 | **$37.20** |
| 0.5 gwei | `76,544,138 * 0.5 * 1e-9 = 0.038272 ETH` | 0.038272 | **$93.00** |
| 2 gwei | `76,544,138 * 2 * 1e-9 = 0.153088 ETH` | 0.153088 | **$372.00** |

Per-contract deployment gas (broadcast receipts):

| Contract | Gas |
| --- | ---: |
| lib BrainLearner (CREATE2) | 2,154,132 |
| lib QRulesV1Duel (CREATE2) | 973,444 |
| lib QRulesV1 (CREATE2) | 5,150,098 |
| lib QRaceCkpt (CREATE2) | 999,161 |
| lib QRaceRunner (CREATE2) | 4,093,908 |
| TrackManager | 1,673,154 |
| QRaceEngine (+ creates BrainStore) | 7,194,451 |
| Treasury | 867,652 |
| PocketGP | 5,646,151 |
| Bytes | 456,503 |
| PetNFT | 650,252 |
| WorldCampaign | 2,720,588 |
| MirrorChapter | 1,531,691 |
| WorldLoops | 2,526,838 |
| PetLens | 1,018,226 |
| Standings | 508,597 |
| DailyMaze | 1,687,477 |
| Workshop | 2,567,788 |
| WorldRegistry | 3,443,834 |
| WagerEscrow | 5,197,753 |
| Wagers | 2,183,784 |
| GhostPack | 1,156,175 |
| Tournament | 1,586,580 |
| Breeding | 773,463 |
| Genesis | 562,523 |
| CommunityCampaign | 3,192,351 |
| InvertedGhost | 3,096,722 |
| CommunityLoops | 1,993,163 |
| **CREATE subtotal** | **65,606,459** |
| CALL subtotal (wiring + 11×addTrack + 5×setTier + setDuelTrack) | 10,937,679 |
| **GRAND TOTAL** | **76,544,138** |

Runtime sizes (EIP-170 limit 24,576; `forge build --sizes src/`): PocketGP
23,958 (618 B headroom — the tightest), WagerEscrow 23,607 (969), QRulesV1
23,524 (1,052), BrainStore 20,724 (3,852), QRaceRunner 18,651, WorldRegistry
15,678, CommunityCampaign 14,421, InvertedGhost 13,958, WorldCampaign 12,227,
QRaceEngine 11,354 (initcode 32,965 < 49,152). Every src contract fits.

### Local dry run (reproduce the numbers)

```bash
anvil --port 8561                                    # EIP-170 enforced (no --code-size-limit)
# stub CDT (18 dec) + stub USDC (6 dec): any 18/6-decimal ERC20 with decimals()
export CDT=<stub18> USDC=<stub6> OWNER=0xf39F…2266 MANIFEST=./cache/deploy-mainnet-sim.json
forge script script/DeployMainnet.s.sol:DeployMainnet --rpc-url http://127.0.0.1:8561 --sender $OWNER            # simulate
forge script script/DeployMainnet.s.sol:DeployMainnet --rpc-url http://127.0.0.1:8561 --private-key <anvil0> --broadcast --slow
# then RegisterWorlds (TRACK_MANAGER, WORLD_CAMPAIGN, MIRROR_CHAPTER, WAGER_ESCROW)
# and RegisterStarters (ENGINE, GENESIS) from the same key — both verified 2026-09-28.
```

### Etherscan verification

Real addresses do not exist until after deploy — use `--verify` inline (above) so
forge verifies each contract automatically, or verify manually afterward. One line
per contract, substituting the deployed address and its constructor-arg ABI-encoding:

> **Linked libraries + BrainStore (EIP-170 split, 2026-09-27).** QRaceEngine
> now links five libraries: QRaceRunner, QRulesV1, QRulesV1Duel, BrainLearner
> and QRaceCkpt (research/rules-modules.md). forge deploys them from the
> deployer key before the stack; their addresses are in the manifest.
>
> - Verify each library first; they take no constructor args.
> - Then pass the links with `--libraries <path>:<Name>:<addr>`:
>   - QRaceEngine: QRaceRunner, QRulesV1Duel, plus BrainLearner and QRulesV1
>     in its initcode;
>   - QRaceRunner: QRaceCkpt;
>   - QRulesV1: QRulesV1Duel;
>   - BrainStore: BrainLearner.
> - The engine CREATES the BrainStore in its constructor, so there is no
>   separate tx. Verify it at `engine.brainStore()` with constructor args
>   `(address owner, address engine)`.
> - Gas re-measured 2026-09-28 (table above). The engine's runtime is
>   11,354 B and its initcode 32,965 B.

```bash
# Constructors with args need --constructor-args $(cast abi-encode "constructor(...)" ...)
forge verify-contract <TRACKMANAGER_ADDR> src/TrackManager.sol:TrackManager --chain-id 1 --etherscan-api-key $ETHERSCAN_API_KEY   # no args
forge verify-contract <ENGINE_ADDR>       src/QRaceEngine.sol:QRaceEngine   --chain-id 1 --etherscan-api-key $ETHERSCAN_API_KEY --constructor-args $(cast abi-encode "constructor(address)" <TRACKMANAGER_ADDR>)
forge verify-contract <TREASURY_ADDR>     src/Treasury.sol:Treasury         --chain-id 1 --etherscan-api-key $ETHERSCAN_API_KEY --constructor-args $(cast abi-encode "constructor(address)" $USDC)
forge verify-contract <GAME_ADDR>         src/PocketGP.sol:PocketGP         --chain-id 1 --etherscan-api-key $ETHERSCAN_API_KEY --constructor-args $(cast abi-encode "constructor(address,address,address)" <ENGINE_ADDR> <TRACKMANAGER_ADDR> $USDC)
forge verify-contract <TOKEN_ADDR>        src/Bytes.sol:Bytes               --chain-id 1 --etherscan-api-key $ETHERSCAN_API_KEY --constructor-args $(cast abi-encode "constructor(address)" <GAME_ADDR>)
forge verify-contract <PETNFT_ADDR>       src/PetNFT.sol:PetNFT             --chain-id 1 --etherscan-api-key $ETHERSCAN_API_KEY --constructor-args $(cast abi-encode "constructor(address)" <GAME_ADDR>)
forge verify-contract <PETLENS_ADDR>      src/PetLens.sol:PetLens           --chain-id 1 --etherscan-api-key $ETHERSCAN_API_KEY --constructor-args $(cast abi-encode "constructor(address,address)" <GAME_ADDR> <PETNFT_ADDR>)
forge verify-contract <STANDINGS_ADDR>    src/Standings.sol:Standings       --chain-id 1 --etherscan-api-key $ETHERSCAN_API_KEY   # no args
forge verify-contract <DAILYMAZE_ADDR>    src/DailyMaze.sol:DailyMaze       --chain-id 1 --etherscan-api-key $ETHERSCAN_API_KEY --constructor-args $(cast abi-encode "constructor(address)" <TRACKMANAGER_ADDR>)
forge verify-contract <WORKSHOP_ADDR>     src/Workshop.sol:Workshop         --chain-id 1 --etherscan-api-key $ETHERSCAN_API_KEY --constructor-args $(cast abi-encode "constructor(address,address,address,address,address)" <TRACKMANAGER_ADDR> <ENGINE_ADDR> <GAME_ADDR> <TOKEN_ADDR> <PETLENS_ADDR>)
forge verify-contract <WAGERS_ADDR>       src/Wagers.sol:Wagers             --chain-id 1 --etherscan-api-key $ETHERSCAN_API_KEY --constructor-args $(cast abi-encode "constructor(address,address,address,address)" <ENGINE_ADDR> <TOKEN_ADDR> <GAME_ADDR> <PETLENS_ADDR>)
forge verify-contract <GHOSTPACK_ADDR>    src/GhostPack.sol:GhostPack       --chain-id 1 --etherscan-api-key $ETHERSCAN_API_KEY --constructor-args $(cast abi-encode "constructor(address)" <ENGINE_ADDR>)
forge verify-contract <TOURNAMENT_ADDR>   src/Tournament.sol:Tournament     --chain-id 1 --etherscan-api-key $ETHERSCAN_API_KEY --constructor-args $(cast abi-encode "constructor(address,address,address,address)" <TOKEN_ADDR> <WAGERS_ADDR> <GAME_ADDR> <PETLENS_ADDR>)
forge verify-contract <BREEDING_ADDR>     src/Breeding.sol:Breeding         --chain-id 1 --etherscan-api-key $ETHERSCAN_API_KEY --constructor-args $(cast abi-encode "constructor(address,address,address,address,address,address)" <PETNFT_ADDR> <GAME_ADDR> <ENGINE_ADDR> <TOKEN_ADDR> $USDC <TREASURY_ADDR>)
# 2026-09-28 additions (constructor args exactly as script/DeployStack.sol passes them):
#   WorldCampaign(engine, petNFT, usdc, treasury) · MirrorChapter(engine, worldCampaign)
#   WorldLoops(engine, worldCampaign, bytes) · WorldRegistry(workshop, cdt, revDistributor|treasury)
#   WagerEscrow(engine, bytes, workshop, worldRegistry) · Genesis(engine, game, usdc, treasury)
#   CommunityCampaign(engine, worldRegistry, petNFT, worldCampaign)
#   InvertedGhost(engine, worldRegistry, workshop, trackManager, petNFT, communityCampaign, worldCampaign, cdt, bytes, true)
#   CommunityLoops(engine, worldRegistry, communityCampaign, cdt, bytes)
```

---

## 2. Rival training cost

Rival training is **deliberately excluded from the deploy script** — it is too
large for one broadcast — and runs post-deploy via **`scripts/train-rivals.sh`**
in small, resumable `cast send` batches (BATCH=10 races/tx). Point it at mainnet:

```bash
RPC="$MAINNET_RPC_URL" SENDER="$OWNER" scripts/train-rivals.sh
```

### How many races?

The Deploy comments and this task both say "~8,000 races." **The actual script
sums to 5,280 races** (`scripts/train-rivals.sh` `BUDGETS`):

| Tier | Slot budgets | Races |
| --- | --- | ---: |
| rookie | 96 / 160 / 224 | 480 |
| street | 144 / 240 / 336 | 720 |
| pro | 192 / 320 / 448 | 960 |
| qmgoo | 288 / 480 / 672 | 1,440 |
| qmfork15 | 336 / 560 / 784 | 1,680 |
| **Total** | | **5,280** |

### Gas per race (measured)

Measured on-chain via `cast estimate` of a 10-race `trainRival` batch on the live
anvil game, per tier: **tier 0 ≈ 2.76M, tier 2 ≈ 1.93M, tier 4 ≈ 2.87M gas/race**.
Blended representative ≈ **2.5M gas/race**; ~3.0M is a safe conservative upper
bound (matches the task's "~3M cold-start" figure for the larger tracks).

Total training gas ≈ `5,280 races * 2.5M = 13,200,000,000 gas`
(conservative `* 3.0M = 15,840,000,000 gas`).

| Gas price | @2.5M/race (13.2B gas) | @3.0M/race (15.84B gas) |
| --- | --- | --- |
| 0.2 gwei | `13.2e9 * 0.2 * 1e-9 = 2.64 ETH → $6,415` | `3.168 ETH → $7,698` |
| 0.5 gwei | `13.2e9 * 0.5 * 1e-9 = 6.60 ETH → $16,038` | `7.92 ETH → $19,246` |
| 2 gwei | `13.2e9 * 2 * 1e-9 = 26.4 ETH → $64,152` | `31.68 ETH → $76,982` |

**This is a five-figure line item at 0.5 gwei and above.** Plan for it explicitly.

### Mitigations

- **(a) Train fewer rivals per tier at launch.** Cut per-slot budgets in
  `train-rivals.sh` (rivals still play, just less polished); refine later by
  re-running with higher budgets — training is additive/resumable.
- **(b) Stagger over low-fee windows.** The script is resumable: each `(tier,slot)`
  records completion in `ui/.rivals-progress/`, so a killed run continues instead
  of restarting. Run it in chunks whenever base fee dips.
- **(c) Launch tiers progressively.** Ship rookie/street first (480+720 = 1,200
  races ≈ $3–3.7k at 0.5 gwei), open higher tiers as you train them.

### No offline/import shortcut — verified

There is **no offline training or brain-import path**. `QRaceEngine` exposes
`getBrain()` (read-only export of the Q-table) and `brainStats()`, but the only
functions that *write* a brain are `trainRival()`, `resetBrain()`, and
`breedBrains()` — all execute the full engine **on-chain**. There is no
`setBrain`/`writeBrain`/`importBrain` (verified: `grep -niE 'setBrain|importBrain|writeBrain' src/QRaceEngine.sol` → none). **This cost has no workaround** beyond
the three mitigations above.

---

## 3. Post-deploy

### DailyMaze first roll

`DailyMaze.rollDailyMaze()` (src/DailyMaze.sol:38) is **permissionless** — the
first caller each day pays the gas to generate that day's shared maze; everyone
then races the same track. Roll it once right after deploy so day-one players
don't eat the cold-roll cost (up to 6 seed attempts).

### App-side address sync

The app repo (`/Users/EBmic/membrane-app`) syncs addresses via
**`scripts/sync-addresses.ts`** (confirmed present). It reads the game's manifest
from **`q-racing/ui/deployment.json`** (mapping `game→qgamePocketGP`,
`petNFT→qgamePetNFT`, etc.) plus `q-racing/ui/dex.json`, and writes
**`config/evm/addresses.json`** — which today only contains a **`31337`** section
(no chain `1`). To wire mainnet:

- The mainnet script writes **`ui/deployment.mainnet.json`**, but the app's
  sync reads **`ui/deployment.json`**. Either copy `deployment.mainnet.json` →
  `deployment.json` before syncing, or point the sync at the mainnet file.
- Run `pnpm sync-addresses 1` (with `MEMBRANE_SOLIDITY_PATH` set) so the `qgame.*`
  keys and a new `"1"` chain section land in `config/evm/addresses.json`.
- *(Read-only inspection only — do not edit membrane-app as part of this deploy.)*

### DEX / aggregator note

The app's payment quotes (`membrane-app/lib/payments/quotes.ts`, confirmed
present) price a CDT fee paid in USDC/ETH by quoting a **UniswapV2Router02-style
pool via `getAmountsIn`** (exact-out). On mainnet this needs **either a real CDT
liquidity pool** the router can quote against **or a 0x / LI.FI adapter**
implementing the `QuoteSource` interface. Without one, the pay-in-USDC/ETH path
has no route. Confirm CDT mainnet liquidity (or wire an aggregator adapter) before
enabling non-CDT payment in the UI.

### Ownership verification checklist

`owner()` of each must equal `OWNER` (the script already asserts this, but
re-verify on-chain post-broadcast):

- [ ] `TrackManager.owner() == OWNER`
- [ ] `QRaceEngine.owner() == OWNER`
- [ ] `PocketGP.owner() == OWNER`
- [ ] `GhostPack.owner() == OWNER`
- [ ] `Tournament.owner() == OWNER`
- [ ] `Standings.owner() == OWNER`
- [ ] `Wagers.owner() == OWNER`
- [ ] `WorldCampaign / MirrorChapter / WorldLoops / Genesis / Treasury / WagerEscrow .owner() == OWNER`
- [ ] `BrainStore.owner() == OWNER` and `BrainStore.writers(engine)`; `engine.rulesModule(1) == QRulesV1`
- [ ] `CommunityCampaign.deployer() == OWNER`; `invertedGhost()` / `loops()` set
- [ ] `PocketGP.treasury() == Treasury`, `PocketGP.genesis() == Genesis`
- [ ] `Treasury.recorder() == WorldLoops`, `WorldLoops.treasury() == Treasury`, `Treasury.sink() == 0` (until the Transmuter)
- [ ] `Treasury.usdc() == USDC` (6 decimals)

~~Also confirm `PocketGP.revDistributor() == REV_DISTRIBUTOR`.~~ SUPERSEDED
2026-09-27/28: PocketGP has no revDistributor; fees go to the Treasury.

### Post-deploy steps (in order)

1. `RegisterWorlds.s.sol` (env TRACK_MANAGER, WORLD_CAMPAIGN, MIRROR_CHAPTER,
   WAGER_ESCROW) — W1-W6, the M5 chapter, the 8-pet venue presets.
2. `RegisterStarters.s.sol` (env ENGINE, GENESIS) — the three Genesis lines.
3. WorldLoops per-world `registerDaily` / `registerWorldGhost` (owner judgment;
   RegisterWorlds.s.sol tail).
4. `scripts/train-rivals.sh` (§2).
5. `DailyMaze.rollDailyMaze()` once.
6. Later, once the Transmuter is live: TransmuterSenioritySink +
   `treasury.setSink` (SET-ONCE).
7. Optional rules-module extensions (research/rules-modules.md §4a): a v2
   learner / kind codec is registered by the BrainStore owner
   (`setLearner` / `setKindOps`, SET-ONCE) — no redeploy.

### Rollback stance — none

These contracts are **immutable and unpausable**. Verified: no proxy/upgrade
pattern, no `delegatecall`, no `pause`/`whenNotPaused`, no `selfdestruct`, no
initializer (`grep -rniE 'pause|upgradeTo|delegatecall|selfdestruct|proxy|initializer' src/*.sol` → only doc comments in Bytes/PetNFT stating "no pause"). Ownership itself
cannot be transferred either (§0). **A bad deploy cannot be fixed in place** — the
only remedy is to **redeploy the full stack fresh and re-point the app config** at
the new addresses. Treat the dry-run and the ownership/decimals guard rails as the
last line of defense, because there is no post-deploy correction.

---

*Generated from a local anvil simulation of `script/DeployMainnet.s.sol`. Deploy
gas total 43,567,864; ETH = $2,430. Re-run the simulation to refresh numbers if
the contracts change.*
