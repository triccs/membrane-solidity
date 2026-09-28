# Q-Racing / Pocket GP — Mainnet Deploy Runbook

Production deploy procedure for `script/DeployMainnet.s.sol` (Ethereum mainnet,
chain-id 1). All gas numbers below come from a real `forge script` simulation
against local anvil (chain 31337) — not estimates. ETH priced at **$2,430**
throughout.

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
and re-verifies `owner() == OWNER` on all seven owned contracts at the end
(reverting otherwise). If `OWNER` is a multisig, broadcast via a signing flow that
lets the multisig be the transaction sender.

---

## 1. Pre-flight

### Required env vars

| Var | Meaning | Source |
| --- | --- | --- |
| `CDT` | Real 18-decimal CDT token address | **confirm with team** — the mainnet MembraneToken CDT deployment |
| `REV_DISTRIBUTOR` | Fee recipient (hatch fee + breeding cut) | **confirm with team** — the mainnet RevenueDistributor |
| `OWNER` | Final owner = the broadcasting key | **confirm with team** — the protocol multisig |

Guard rails in `run()` revert early if any of the three is the zero address, if
`msg.sender != OWNER`, or if `CDT.decimals()` is not 18 (probed via try/catch;
reverts `CDTNoDecimals` if the token omits `decimals()`, `CDTDecimalsNot18` if it
returns anything else).

### Forge broadcast flags

The script uses `vm.startBroadcast()` with no key argument — the deployer key is
injected by the CLI. Supply it one of the standard ways:

```bash
export CDT=0x…              # confirm with team
export REV_DISTRIBUTOR=0x…  # confirm with team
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

**Total deploy gas (from simulation): 43,567,864.** Fund the deployer with at
least this much headroom:

| Gas price | Arithmetic (`gas * gwei * 1e-9 * 2430`) | ETH | USD |
| --- | --- | --- | --- |
| 0.2 gwei | `43,567,864 * 0.2 * 1e-9 = 0.008714 ETH` | 0.008714 | **$21.17** |
| 0.5 gwei | `43,567,864 * 0.5 * 1e-9 = 0.021784 ETH` | 0.021784 | **$52.93** |
| 2 gwei | `43,567,864 * 2 * 1e-9 = 0.087136 ETH` | 0.087136 | **$211.74** |

Per-contract deployment gas (CREATE txs; sim numbers):

| Contract | Gas |
| --- | ---: |
| trackManager | 1,231,516 |
| engine | 6,679,085 |
| game (PocketGP) | 6,742,751 |
| token (Bytes) | 593,453 |
| petNFT | 845,327 |
| petLens | 1,323,693 |
| standings | 661,176 |
| dailyMaze | 2,171,807 |
| workshop | 2,783,345 |
| wagers | 2,721,529 |
| ghostPack | 1,388,426 |
| tournament | 2,062,569 |
| breeding | 1,008,234 |
| **CREATE subtotal** | **30,212,911** |
| CALL subtotal (wiring + 11×addTrack + 5×setTier + setDuelTrack) | 13,354,953 |
| **GRAND TOTAL** | **43,567,864** |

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
> - The CREATE gas figures below predate the split; re-measure with a dry
>   run. The engine's runtime is 11,123 B and its initcode 31,382 B.

```bash
# Constructors with args need --constructor-args $(cast abi-encode "constructor(...)" ...)
forge verify-contract <TRACKMANAGER_ADDR> src/TrackManager.sol:TrackManager --chain-id 1 --etherscan-api-key $ETHERSCAN_API_KEY   # no args
forge verify-contract <ENGINE_ADDR>       src/QRaceEngine.sol:QRaceEngine   --chain-id 1 --etherscan-api-key $ETHERSCAN_API_KEY --constructor-args $(cast abi-encode "constructor(address)" <TRACKMANAGER_ADDR>)
forge verify-contract <GAME_ADDR>         src/PocketGP.sol:PocketGP         --chain-id 1 --etherscan-api-key $ETHERSCAN_API_KEY --constructor-args $(cast abi-encode "constructor(address,address,address)" <ENGINE_ADDR> <TRACKMANAGER_ADDR> $CDT)
forge verify-contract <TOKEN_ADDR>        src/Bytes.sol:Bytes               --chain-id 1 --etherscan-api-key $ETHERSCAN_API_KEY --constructor-args $(cast abi-encode "constructor(address)" <GAME_ADDR>)
forge verify-contract <PETNFT_ADDR>       src/PetNFT.sol:PetNFT             --chain-id 1 --etherscan-api-key $ETHERSCAN_API_KEY --constructor-args $(cast abi-encode "constructor(address)" <GAME_ADDR>)
forge verify-contract <PETLENS_ADDR>      src/PetLens.sol:PetLens           --chain-id 1 --etherscan-api-key $ETHERSCAN_API_KEY --constructor-args $(cast abi-encode "constructor(address,address)" <GAME_ADDR> <PETNFT_ADDR>)
forge verify-contract <STANDINGS_ADDR>    src/Standings.sol:Standings       --chain-id 1 --etherscan-api-key $ETHERSCAN_API_KEY   # no args
forge verify-contract <DAILYMAZE_ADDR>    src/DailyMaze.sol:DailyMaze       --chain-id 1 --etherscan-api-key $ETHERSCAN_API_KEY --constructor-args $(cast abi-encode "constructor(address)" <TRACKMANAGER_ADDR>)
forge verify-contract <WORKSHOP_ADDR>     src/Workshop.sol:Workshop         --chain-id 1 --etherscan-api-key $ETHERSCAN_API_KEY --constructor-args $(cast abi-encode "constructor(address,address,address,address,address)" <TRACKMANAGER_ADDR> <ENGINE_ADDR> <GAME_ADDR> <TOKEN_ADDR> <PETLENS_ADDR>)
forge verify-contract <WAGERS_ADDR>       src/Wagers.sol:Wagers             --chain-id 1 --etherscan-api-key $ETHERSCAN_API_KEY --constructor-args $(cast abi-encode "constructor(address,address,address,address)" <ENGINE_ADDR> <TOKEN_ADDR> <GAME_ADDR> <PETLENS_ADDR>)
forge verify-contract <GHOSTPACK_ADDR>    src/GhostPack.sol:GhostPack       --chain-id 1 --etherscan-api-key $ETHERSCAN_API_KEY --constructor-args $(cast abi-encode "constructor(address)" <ENGINE_ADDR>)
forge verify-contract <TOURNAMENT_ADDR>   src/Tournament.sol:Tournament     --chain-id 1 --etherscan-api-key $ETHERSCAN_API_KEY --constructor-args $(cast abi-encode "constructor(address,address,address,address)" <TOKEN_ADDR> <WAGERS_ADDR> <GAME_ADDR> <PETLENS_ADDR>)
forge verify-contract <BREEDING_ADDR>     src/Breeding.sol:Breeding         --chain-id 1 --etherscan-api-key $ETHERSCAN_API_KEY --constructor-args $(cast abi-encode "constructor(address,address,address,address,address,address)" <PETNFT_ADDR> <GAME_ADDR> <ENGINE_ADDR> <TOKEN_ADDR> $CDT $REV_DISTRIBUTOR)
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

Also confirm `PocketGP.revDistributor() == REV_DISTRIBUTOR`.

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
