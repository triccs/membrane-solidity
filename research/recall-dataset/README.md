# Recall Coverage Dataset

This package builds the dataset that `docs/RESEARCH-RECALL-COVERAGE-DATASET.md` specifies (the spec is the contract).
The dataset measures how much of a position its venue returns before Membrane sells collateral, during the events where
that matters. It replays real loop positions through the Membrane liquidation mechanism, with recall from a
`CuratorVault`, beside the incumbent protocol's own liquidation.

Release `0.1.0-offline` uses only the pinned offline sources:

- **E4 (EV-4, EV-4s):** the 149 Morpho PT-reUSD-10DEC2026 loopers at block 25,829,822.
- **E1 (EV-1):** the 2,350-account Aave census of Oct 10, 2025.

Data from an RPC node (`FORK_URL`) is not in this release. See [What the RPC path adds](#the-rpc-path).
The results are in [`data/RESULTS.md`](data/RESULTS.md).

## Run it

Requirements: Node ≥ 22.6, which runs TypeScript through `--experimental-strip-types`. The package has no npm
dependencies.

```sh
npm run fetch-sources   # clones the three pinned sources into .cache/ (scripts/fetch-sources.sh)
npm test                # node:test, every test/*.test.ts
npm run build           # writes data/: the §7.1 tables, MANIFEST.json, RESULTS.md (~2 min)
```

You can pass these options to the build:

```sh
npm run build -- --ts=1791158400      # build timestamp (unix s); without it the CLI reads the clock and records that
npm run build -- --grid=full          # the full factorial (~4 M replays; large and slow); default: release
npm run build -- --grid=smoke         # a small grid for checks
npm run build -- --out=/tmp/rcd       # write somewhere other than data/
npm run build -- --no-gate1           # skip the gate 1 census_compat rows (saves ~4 s)
```

Environment variables:

- `RCD_SALT`: the wallet-hash salt. Without it, hashes use the repo's `DEV_SALT`. Those hashes are **not private**, and
  `MANIFEST.json` marks them as not publishable.
- `RCD_CACHE_DIR`: a different location for `.cache/`.
- `FORK_URL`: an archive node for the pullers in `src/sources/pull/`. The build does not call them yet.

## What the build writes

Every table is written as both `<table>.csv` and `<table>.jsonl`. A table whose CSV or JSONL is larger than 4 MB is
written gzip-compressed (`.csv.gz` / `.jsonl.gz`).

| Table | Content |
| --- | --- |
| `events` | EV-1 … EV-4s (spec §5) |
| `venues` | The two E4 Morpho markets, the proxy DV, the 15 synthetic `CuratorVault`s, and the Pendle market |
| `venue_state` | Wamia's t0 Morpho rows, plus the Pendle market state at each Wamia block |
| `transmuter_state` | The `TM-unbound` scenario row (the task calls this table "return_leg") |
| `oracle_paths` | The 7 E4 oracles on EV-4 and EV-4s, one row per keeper tick |
| `positions` | The E4 loopers (clustered) and the E1 census accounts. Wallets appear as salted hashes only |
| `replays` | The incumbent and Membrane rows for E4, plus the E1 rows under `mechanism = spec` and `census_compat` |
| `hypotheses` | One rung-0 row per tested cell, plus the gate 1 rows (two per census row) |

The build also writes two documents:

- `MANIFEST.json`: source commits, row counts, proxy and bound counts, the grid, the proxy register, label counts,
  validations and what was not written.
- `RESULTS.md`: the results summary, rendered from the rows.

The calibration module owns `data/calibration/` (the gate 1 report). The build does not write there.

## How to change it

All modeling choices are named and exported constants. Change the constant, then run `npm run build` again. The
proxy register in `MANIFEST.json` lists each constant that an output depends on.

| To change | Edit |
| --- | --- |
| Which cells run (events, oracles, class/M points, LTV maps, legs, policies, size lines, latencies, bounds) | `src/replay/grid.ts`: the `RELEASE_GRID` blocks, `E4_CLASS_POINTS`. Use `--grid=full` for the full cross product |
| The external venue's liquidity proxy (best/worst sides) | `src/replay/e4.ts` `VENUE_LIQUIDITY_PROXY` |
| The PT sale discount | `src/replay/e4.ts` `PT_SALE_DISCOUNT_PROXY` |
| The oracle formulas, the ESA band, the capped-discount cap, the EV-4s ramp, the tick schedule | `src/replay/paths.ts` |
| Protocol parameters (liqFee, stipend, debt minimum, delay, window presets) | `src/membrane/params.ts`. Every value cites the contract |
| Keeper behaviour | `src/membrane/episode.ts` `KEEPER_RULES` |
| The E1 engine choices (latency, sale discount, window class by line, flat price for rows with no series) | `src/replay/e1.ts` |
| The looper filter and cluster bands | `src/sources/clusters.ts` |
| The USD assumptions (USDC/USDT and the PT asset at $1) | `src/sources/wamia.ts` `LOAN_ASSET_USD`, `PT_ASSET_USD` |
| When gzip is used and how numbers are formatted | `src/replay/io.ts` |

## Module map

| Path | What it does |
| --- | --- |
| `src/schema.ts` | §7.1 row types and `cellKey` (shared) |
| `src/common/contracts.ts` | The seams between modules: `Tick`, `PricePath`, `RecallVenue`, `SaleModel`, `MembraneConfig` (shared) |
| `src/sources/` | Offline loaders: Wamia (E4), membrane-app (E1), kaskad. Also the event registry, clustering, the ABI/keccak/RPC client, and the pullers in `pull/` |
| `src/venues/` | External exit models: Aave, Morpho/MetaMorpho/Vault V2, Pendle, Curve, sUSDe cooldown, the §6.3 fill rule |
| `src/incumbents/` | Morpho Blue and Aave v3 liquidation (exact ports plus rule liquidators), SALR |
| `src/membrane/` | The Membrane engine: one keeper call (`engine.ts`), the keeper schedule (`episode.ts`), the synthetic `CuratorVault` and the Transmuter return leg |
| `src/calibration/` | Gate 1 against the oct10 census (`census_compat`, vendored census engine) |
| `src/replay/` | The integration: `paths.ts` (E4 oracles), `e4.ts`, `e1.ts`, `grid.ts`, `score.ts` (cells and the clean-story test), `io.ts`, `results.ts`, `build.ts` (CLI) |
| `test/` | `<module>*.test.ts`, run by `npm test` |

## Sources and licences

The build reads these repositories from `.cache/`, pinned by `scripts/fetch-sources.sh`. Nothing in the table is
vendored into this repo.

| Source | Commit | Licence | Used for |
| --- | --- | --- | --- |
| [HediKharouf0/Wamia](https://github.com/HediKharouf0/Wamia) | `f54a161e` | ISC (in `package.json`; the repo has no LICENSE file) | E4 positions, the oracle and Pendle path, liquidation transactions and totals |
| [mryavascann/kaskad](https://github.com/mryavascann/kaskad) (PR #11 head) | `ae1a3e57` | MIT (`LICENSE`, © 2026 Rıfat Buğra Yavaşcan and Marwa İpek) | E1 block anchors and liquidation cross-checks |
| [The-Membrane/membrane-app](https://github.com/The-Membrane/membrane-app) (`evm-migration`) | `28c674d1` | The owner's repository. It has no licence file at this commit | The E1 census (`evidence.json`, `prices-1m.json`) and gate 1 |

`src/calibration/vendor/` holds verbatim copies of membrane-app's `curePath.ts` and `membrane.ts`. Each file starts
with an attribution header.

Two code bases are in play, and every Membrane replay names the one it models in `return_leg`:

- **master** `32056e97`: the replay baseline.
- **carry** `236cdf97` (`origin/feat/curator-incentives-integration`): its return leg only.

Protocol rules cite these two code bases by `file:line`. External protocols are cited as `repo@commit:path:line`.

## The RPC path

`src/sources/rpc.ts` creates a JSON-RPC client from `FORK_URL`. Without it, the client throws; it never falls back to a
public endpoint. The client batches requests, retries on errors, and halves the `getLogs` block range when the provider
refuses it. The pullers in `src/sources/pull/` read the following:

| Puller | What it reads |
| --- | --- |
| Morpho | `market(id)`, positions, `Liquidate` logs, venue-state series |
| Pendle | `readState(router)`, `_storage()`, `observe()`, implied-rate history |
| Aave | Reserve state, flows, venue-state series |
| Curve | Depth at 10/50/200 bps |
| sUSDe | Cooldown |
| Membrane | §7.3 post-launch events |

The pullers are tested against a mock node only. No RPC is reachable from the build container, and `build.ts` does not
call the pullers yet. `data/RESULTS.md`, section "What FORK_URL unlocks", maps each puller to the proxy it replaces:

- **Morpho `market(id)` per block:** replaces the venue-liquidity pair.
- **`Liquidate` logs:** replace the incumbent upper bound.
- **Pendle state:** replaces the constant sale discount and the flat pre-t0 TWAP.
- **The implied-rate history:** replaces the capped-discount cap.
