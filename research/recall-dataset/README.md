# Recall Coverage Dataset

This package builds the dataset that `docs/RESEARCH-RECALL-COVERAGE-DATASET.md` specifies (the spec is the contract).
The dataset measures how much of a position its venue returns before Membrane sells collateral, during the events where
that matters. It replays real loop positions through the Membrane liquidation mechanism, with recall from a
`CuratorVault`, beside the incumbent protocol's own liquidation.

Release `0.2.0` is built from block-pinned chain tables committed under `data/chain/` (pulled 2026-10-04 from an
Ethereum archive node) and from the pinned offline sources:

- **E4 (EV-4, EV-4s):** the 149 Morpho PT-reUSD-10DEC2026 loopers at block 25,829,822 (the t0 chain build), the
  observed oracle, Pendle and Curve state, every `Liquidate` log, and bbqUSDC's MetaMorpho queue walk per block.
- **E3 (EV-3):** the USD loops on Aave v3 Core at the rsETH exploit block 24,908,285 (the spec's USD-yielding list
  plus syrupUSDT, sDAI and eUSDe, which are labeled as beyond the list), the Core USDC reserve at every
  state-changing block through the end of the lock, steakUSDC hourly, the USDe/USDC Curve price and the underlying
  vault rates per hour (`underlying_prices`), and 30 calm days.
- **E1 (EV-1):** the 2,350-account Aave census of Oct 10, 2025 (membrane-app), cross-checked against the E1 chain pull.
- **EV-2** is not pulled (vault and market ids per chain, MQ-7).

The build itself makes **no RPC call**: it reads only `data/chain/` and `.cache/{wamia,kaskad,membrane-app}`. The
results are in [`data/RESULTS.md`](data/RESULTS.md); what changed from 0.1.0 is its second section.

## Run it

Requirements: Node ≥ 22.6, which runs TypeScript through `--experimental-strip-types`. The package has no npm
dependencies.

```sh
npm run fetch-sources   # clones the three pinned sources into .cache/ (scripts/fetch-sources.sh)
npm test                # node:test, every test/*.test.ts (the *.live.test.ts files skip unless RCD_LIVE=1)
npm run build           # writes data/: the §7.1 tables, MANIFEST.json, RESULTS.md (~4 min, ~38 MB; no RPC)
```

You can pass these options to the build:

```sh
npm run build -- --ts=1791144000      # build timestamp (unix s); without it the CLI reads the clock and records that
npm run build -- --grid=full          # the full factorial: 35,280 E4 run specs, up to ~430 M replay rows (impractical; edit a grid block instead)
npm run build -- --grid=smoke         # a small grid for checks
npm run build -- --out=/tmp/rcd       # write somewhere other than data/
npm run build -- --no-gate1           # skip the gate 1 census_compat rows (saves ~4 s)
```

The gate 1 report in `data/calibration/` is written by `node --experimental-strip-types src/calibration/gate1.ts`.

## Pulling the chain inputs

`data/chain/<event>/` holds one JSONL table per pulled quantity (gzip above 4 MB) and a `provenance.json` that records,
per table, its sha256, row count, block range, endpoint hosts, request counts, git head, the canonical-chain check and
its labels. Each table also records the sha256 of the puller source that wrote it (`src_sha256` over the relative-import
closure of `src/sources/pull/run-<event>.ts`, taken when the puller started; `src_files` lists the closure), and its
RPC requests by pull stage. A table that shares a stage with other tables (E3 utilization and reserve state, the
MetaMorpho tables) carries that whole stage's requests and says so in its labels. `src/sources/chain.ts` is the only reader the build uses: it checks each table's sha256 against
`provenance.json` and every row against a typed column spec, and fails loudly on a shape change.

```sh
npm run pull            # pull:e4, pull:e3, pull:e1 in turn
npm run pull:e4 -- --only=pendle,curve --created-at=2026-10-04T00:00:00Z
```

- The container reaches the network only through its proxy: the npm scripts set `NODE_USE_ENV_PROXY=1`.
- `FORK_URL` (or `RECORDER_RPC_URL`): a keyed archive endpoint, preferred when set. It holds an API key: the client
  logs and records only its host, never the URL. Without it the pullers use a pool of public endpoints.
- Responses are cached under `.cache/rpc/` (content-addressed, gzip; `RCD_RPC_CACHE_DIR` moves it,
  `RCD_RPC_CACHE=off` disables it), so a re-run costs only cache reads.
- Every value is block-pinned; contract addresses are verified on chain (code size and identity calls; the `contracts`
  tables of e4 and e1) and decimals are read, never assumed. Each puller cross-checks a sample on a second endpoint
  (`crosscheck` tables). The committed pull used public endpoints and the dev salt.

## Environment variables

- `RCD_SALT`: the wallet-hash salt (pullers and build). Without it, hashes use the repo's `DEV_SALT`. Those hashes are
  **not private**, and `MANIFEST.json` marks them as not publishable. The committed chain tables use the dev salt.
- `RCD_CACHE_DIR`: a different location for `.cache/`.
- `FORK_URL` / `RECORDER_RPC_URL`, `RCD_RPC_CACHE_DIR`, `RCD_RPC_CACHE`, `RCD_CREATED_AT`: pullers only (above).

## What the build writes

Every table is written as `<table>.csv` and `<table>.jsonl`. A table whose CSV or JSONL is larger than 4 MB is written
gzip-compressed (`.csv.gz` / `.jsonl.gz`). When a table's compressed JSONL is still above 4 MiB, the JSONL duplicate is
**dropped** and the CSV holds the same rows (`MANIFEST.json` `tables.<name>.dropped_jsonl`; in 0.2.0: `replays` and
`hypotheses`).

| Table | Content |
| --- | --- |
| `events` | EV-1 … EV-4s with the chain-resolved blocks and times (EV-2 still estimated; the EV-3 end is the labeled 1 h fallback) |
| `venues` | E4: the two Morpho markets, bbqUSDC and the USDT MetaMorpho vault, the Pendle market, the Curve pool, the DV and the synthetic `CuratorVault`s; E3: the Core USDC/USDT reserves, steakUSDC, its DV and vaults |
| `venue_state` | Per-block Morpho market and MetaMorpho walk rows (the walk is at stored totals, labeled), Pendle state with its depth curve, E3 reserve rows, and one reference row per synthetic CuratorVault / DV layer (the state a replay starts from) |
| `transmuter_state` | `TM-unbound`, `TM-launch-1` and `TM-launch-10` reference rows (E4 t0 and E3 start) |
| `oracle_paths` | The 7 E4 oracles on EV-4 (the pulled grid blocks) and EV-4s, one row per keeper tick; EV-3: the USDe/USD mid and its 1 h TWAP from the pulled Curve pool |
| `exit_curves` | What a DV request gets from each external venue over a window (§6.3 fill bounds for par venues; Pendle and Curve depth at 10/50/200 bps vs mid and NAV) |
| `positions` | The E4 t0 positions, the E3 start positions (pure loops clustered, mixed collateral labeled) and the E1 census accounts. Wallets appear as salted hashes only |
| `replays` | Incumbent rows (E4: the observed `Liquidate` logs and the rule line; E3: the observed borrow index), Membrane rows (one per member × latency × rate scenario; a run that read the held venue walk or a sale model is written twice, `bound = best` and `bound = worst`, §7.2), E1 rows under `mechanism = spec` and `census_compat` |
| `hypotheses` | One row per tested cell with its clean-story verdict (§11), the policy counterfactuals (rung 7), and the gate 1 rows |

The build also writes `MANIFEST.json` (inputs and their provenance, `rpc_calls: 0`, row counts, proxy and bound
counts, the grid, the proxy register, label counts, validations, verdict counts) and `RESULTS.md` (rendered from the
rows by `src/replay/results.ts`).

## How to change it

All modeling choices are named and exported constants. Change the constant, then run `npm run build` again. The
proxy register in `MANIFEST.json` lists each constant that an output depends on.

| To change | Edit |
| --- | --- |
| Which cells run (events, oracles, class/M points, LTV maps, legs, policies, size lines, fill bounds, Transmuter scenarios, rate scenarios, latencies) | `src/replay/grid.ts` `RELEASE_GRID`; E3: `src/replay/e3.ts` `E3_RELEASE_GRID`. `--grid=full` runs the factorial |
| Rate scenarios (a-seed, a-track slope, MR-CARRY ova rate, the DV's yielding share), SALR and the calm gap | `src/replay/rates.ts` |
| External liquidity: the venue series, the held-state proxy side and its worst twin (`HELD_WORST_LIQUIDITY_USD`), exit curves | `src/replay/liquidity.ts`, `src/replay/exitCurves.ts` |
| The E4 inputs (venue, sale model and its worst-side Curve exit, incumbent lines, holding days) | `src/replay/e4.ts` |
| The E3 inputs (basket marks, the USDe TWAP and underlying rates, venues, ticks, sale proxy and its worst-side discount, the full-lock threshold) | `src/replay/e3.ts` |
| The oracle formulas, the ESA band, the capped-discount cap, the EV-4s ramp, the tick schedule | `src/replay/paths.ts` |
| The clean-story test and the hypothesis rows | `src/replay/score.ts` |
| Protocol parameters (liqFee, stipend, debt minimum, delay, window presets) | `src/membrane/params.ts`. Every value cites the contract |
| Keeper behaviour | `src/membrane/episode.ts` `KEEPER_RULES` |
| The E1 engine choices | `src/replay/e1.ts` |
| The looper filter and cluster bands | `src/sources/clusters.ts` |
| Event anchors | `src/sources/events.ts` (`E4_CHAIN_ANCHORS`, `E3_CHAIN_ANCHORS`, `E1_CHAIN_ANCHORS`, `RESOLVED_EVENTS`) |
| When gzip is used, how numbers are formatted, when a JSONL is dropped | `src/replay/io.ts`, `src/replay/build.ts` `JSONL_DROP_ABOVE_BYTES` |

## Module map

| Path | What it does |
| --- | --- |
| `src/schema.ts` | §7.1 row types and `cellKey` (shared) |
| `src/common/contracts.ts` | The seams between modules: `Tick`, `PricePath`, `RecallVenue`, `SaleModel`, `MembraneConfig` (shared) |
| `src/sources/` | `chain.ts` (typed, verified loaders of `data/chain/`), the pullers in `pull/` (`run-e4.ts`, `run-e3.ts`, `run-e1.ts`), the RPC client and cache (`rpc.ts`), `chainStore.ts`, the event registry, clustering, and the offline loaders (Wamia, membrane-app, kaskad) |
| `src/venues/` | External exit models: Aave, Morpho/MetaMorpho/Vault V2, Pendle, Curve, sUSDe cooldown, the §6.3 fill rule |
| `src/incumbents/` | Morpho Blue and Aave v3 liquidation (exact ports plus rule liquidators), SALR |
| `src/membrane/` | The Membrane engine: one keeper call (`engine.ts`), the keeper schedule (`episode.ts`), the synthetic `CuratorVault` and the Transmuter return leg |
| `src/calibration/` | Gate 1 against the oct10 census (`census_compat`, vendored census engine) |
| `src/replay/` | The integration: `paths.ts` (E4 oracles), `liquidity.ts`, `rates.ts`, `membraneRun.ts` (one counterpart replay and its rows), `e4.ts`, `e3.ts`, `e1.ts`, `exitCurves.ts`, `grid.ts`, `score.ts`, `io.ts`, `results.ts`, `build.ts` (CLI) |
| `test/` | `<module>*.test.ts`, run by `npm test` |

## Sources and licences

The build reads these repositories from `.cache/`, pinned by `scripts/fetch-sources.sh`. Nothing in the table is
vendored into this repo.

| Source | Commit | Licence | Used for |
| --- | --- | --- | --- |
| [HediKharouf0/Wamia](https://github.com/HediKharouf0/Wamia) | `f54a161e` | ISC (in `package.json`; the repo has no LICENSE file) | 0.1.0's E4 input; in 0.2.0 a cross-check of the chain's loopers and oracle (MANIFEST `validations.wamia_vs_chain`) |
| [mryavascann/kaskad](https://github.com/mryavascann/kaskad) (PR #11 head) | `ae1a3e57` | MIT (`LICENSE`, © 2026 Rıfat Buğra Yavaşcan and Marwa İpek) | E1 block anchors and liquidation cross-checks |
| [The-Membrane/membrane-app](https://github.com/The-Membrane/membrane-app) (`evm-migration`) | `28c674d1` | The owner's repository. It has no licence file at this commit | The E1 census (`evidence.json`, `prices-1m.json`) and gate 1 |

`src/calibration/vendor/` holds verbatim copies of membrane-app's `curePath.ts` and `membrane.ts`. Each file starts
with an attribution header.

Two code bases are in play, and every Membrane replay names the one it models in `return_leg`:

- **master** `32056e97`: the replay baseline.
- **carry** `236cdf97` (`origin/feat/curator-incentives-integration`): its return leg, bonds and rates only.

Protocol rules cite these two code bases by `file:line`. External protocols are cited as `repo@commit:path:line`.
