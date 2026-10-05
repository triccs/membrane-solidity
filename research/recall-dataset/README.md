# Recall Coverage Dataset

This package builds the dataset that `docs/RESEARCH-RECALL-COVERAGE-DATASET.md` specifies (the spec is the contract).
The dataset measures how much of a position its venue returns before Membrane sells collateral, during the events where
that matters. It replays real loop positions through the Membrane liquidation mechanism, with recall from a
`CuratorVault`, beside the incumbent protocol's own liquidation.

Release `0.2.3` is built from block-pinned chain tables committed under `data/chain/` (pulled 2026-10-04 from an
Ethereum archive node), from the owner's raw Oct 10 pull committed under `inputs/oct10/`, and from the pinned offline
sources:

- **E4 (EV-4, EV-4s):** the 149 Morpho PT-reUSD-10DEC2026 loopers at block 25,829,822 (the t0 chain build), the
  observed oracle, Pendle and Curve state, every `Liquidate` log, and bbqUSDC's MetaMorpho queue walk per block.
- **E3 (EV-3):** the USD loops on Aave v3 Core at the rsETH exploit block 24,908,285 (the spec's USD-yielding list
  plus syrupUSDT, sDAI and eUSDe, which are labeled as beyond the list), the Core USDC reserve at every
  state-changing block through the end of the lock, steakUSDC hourly, the USDe/USDC Curve price and the underlying
  vault rates per hour (`underlying_prices`), and 30 calm days.
- **E1 (EV-1):** the 2,350-account Aave census of Oct 10, 2025 (membrane-app), replayed on the owner's raw pull since
  0.2.2 (`E1_REPLAY_INPUT_TIER = 'raw'`: every census_compat replay row equals evidence.json), with validation gate 1 at both tiers:
  `tier = committed` on evidence.json's own rounded fields and `tier = raw` on the owner's raw pull (membrane-app's
  census re-run on it reproduces evidence.json byte for byte); the Morpho USD-loop liquidations of EV-1 from the
  owner's `morpho_liquidations.csv` with their Membrane counterparts (MQ-7); and a row-by-row cross-check of the
  owner's files against the E1 chain pull.
- **EV-2** is not pulled (vault and market ids per chain, MQ-7).

**The recall ask (since 0.2.3).** Master `32056e97` asks each `CuratorVault` for up to the full debt
(`LiquidationEngine.sol:1314-1320,1451-1454`). The owner's direction of 2026-10-05 (spec OQ-18) is to ask only for the
amount from the current LTV down to B; it is **not built**. `policy_scenario = recall_to_B` models it (ask
min(retrievable, D − B·C) at the call's pre-recall state, pre-fee, no dMin floor: `src/membrane/engine.ts`
`RECALL_TO_B_SIZING`; OQ-18 (a) and (b) stay open) and runs beside `baseline` in every grid block that has baseline: E4
core (every oracle), carry, TM-launch, fill bounds and the 10x serve ranks, and every E3 block, venue, leg and rate
scenario. `recall_to_cure` (the lower bound) runs in the E4 policies block and every E3 block. Each recall_to_B row has a
baseline twin whose `cell_key` differs only in `policy_scenario` (one bound pairing per family, `src/replay/grid.ts`
`RECALL_ASK_FAMILY`); E1 has E = 0, so the ask never applies there. The cure test reads L′ = (D − E)/C before the call's
fees (LiquidationEngine.sol:1623) and Step 9 then takes them from collateral (:1922-1931), so a delivered to-B ask lands
at B·C/(C − fees): about B on a large position, above M (still liquidatable, called again until a call reverts
LiquidationRaisedLtv) once the fees exceed C(M − B)/M, which the $20 stipend alone does below about M × $20/(M − B) of
collateral ($587 at M = 0.88). RESULTS and CONCLUSIONS (RA-1, RA-4) count these rows; they bear on OQ-18 (a) without
ruling it. `recall_to_cure` deviates from spec §8.2, which sizes it to R_cure: this release sizes it so a full delivery
lands at M after the cure lane's fees, in CDT before the Transmuter fee (`RECALL_TO_CURE_SIZING = cure_after_fees`). That
target exceeds R_cure, so it is not the smallest ask that cures at the call, and on master the delivered E falls short of
it by the Transmuter fee, so the cure lands just above M. MANIFEST `shared_schema_gaps` records the deviation. `data/RESULTS.md` section "Recall ask: full debt
(master today) vs to B (owner direction, not built)" compares them; MANIFEST `validations.recall_ask` holds the figures
and the replay ids. Never quote a recall_to_B row as today's Membrane behaviour (spec §14).

The build itself makes **no RPC call**: it reads only `data/chain/`, `inputs/oct10/` and
`.cache/{wamia,kaskad,membrane-app}`. The results are in [`data/RESULTS.md`](data/RESULTS.md). The sections after "In short"
say what changed: from 0.2.2, from 0.2.1 to 0.2.2, from 0.2.0 to 0.2.1, and from 0.1.0 to 0.2.0. Its E1 and recall-ask
conclusions are written as the claim, how / why, the evidence, what would refute it, and what it does not show.

## Run it

Requirements: Node ≥ 22.6, which runs TypeScript through `--experimental-strip-types`. The package has no npm
dependencies.

```sh
npm run fetch-sources   # clones the three pinned sources into .cache/ (scripts/fetch-sources.sh)
npm test                # node:test, every test/*.test.ts (the *.live.test.ts files skip unless RCD_LIVE=1)
npm run build           # writes data/: the §7.1 tables, MANIFEST.json, RESULTS.md (~9 min, ~85 MB; no RPC)
```

You can pass these options to the build:

```sh
npm run build -- --ts=1791144000      # build timestamp (unix s); without it the CLI reads the clock and records that
npm run build -- --grid=full          # the full factorial: 55,440 E4 run specs, up to ~680 M replay rows (impractical; edit a grid block instead)
npm run build -- --grid=smoke         # a small grid for checks
npm run build -- --out=/tmp/rcd       # write somewhere other than data/
npm run build -- --no-gate1           # skip gate 1 at both tiers (saves ~10 s): no census_compat rows and no tier = committed rows;
                                      # the tier = raw spec rows (the mechanism correction on the replay inputs) are still written
```

### The two generated tables are not in git

`data/replays.csv.gz` (~55 MB) and `data/hypotheses.csv.gz` (~11 MB) are not committed (owner decision, 2026-10-05):
each rebuild would add them to the git history again. Everything they are built from is committed (the code,
`data/chain/`, `inputs/oct10/`; the pinned `.cache/` sources come from `npm run fetch-sources`), and the build is
deterministic, so one command recreates them byte for byte. `data/MANIFEST.json` (committed) records each file's size
and sha256.

```sh
npm run fetch-sources && npm run build -- --ts=1791144000   # recreates both tables (~9 min)
npm run verify       # rebuild, then fail if anything under data/ differs from the commit (MANIFEST holds the hashes)
npm run test:full    # rebuild, then the whole suite
```

Without them, `npm test` still runs: the tests that read them (the replay-row recomputations in
`test/site.conclusions.test.ts` and one in `test/replay.e1.raw.test.ts`) skip with "run npm run build first", and
`test/release.generated.test.ts` checks any present copy against MANIFEST. `site/conclusions.ts` and
`analysis/scripts/e3Q2.ts` also read them, so build before rerunning those.

## Gate 1 and the owner's raw pull

`inputs/oct10/` holds the owner's raw Oct 10 pull (uploaded 2026-10-04, read-only here): `aave_liquidations_enriched.csv`
(3,111 Aave v3 LiquidationCalls on mainnet, Arbitrum, Optimism and Base), `chainlink_rounds.csv` (343 mainnet rounds)
and `morpho_liquidations.csv` (886 Morpho Blue Liquidates on mainnet and Base). `PROVENANCE.md` there records each
file's rows and sha256; `src/sources/oct10.ts` (and `oct10Morpho.ts` for the Morpho file) refuse a file whose sha256,
row count, header or any cell kind differs. The files keep clear wallet addresses; every table the build writes
carries salted hashes only, and so do the calibration reports (`<chain>:<salted hash>` account keys, `walletKeys`).

The build writes gate 1 (spec §8.2) into `hypotheses` at both tiers, two rows per census row per tier
(`change = census_compat`, verdict pass | miss; `change = spec`, the mechanism correction, verdict n/a), and records
both in `MANIFEST.json` `validations.gate1` / `validations.gate1_raw`. The reports in `data/calibration/` are written
by their CLIs (no RPC; each test checks the committed file is current):

```sh
node --experimental-strip-types src/calibration/gate1.ts             # tier = committed: gate1-report.json, gate1-summary.md
node --experimental-strip-types src/calibration/gate1Raw.ts          # tier = raw: gate1-raw-report.json, gate1-raw-summary.md (~5 s)
node --experimental-strip-types src/calibration/oct10Crosscheck.ts   # the owner's files vs data/chain/e1: oct10-crosscheck.json
node --experimental-strip-types src/calibration/vendor/vendorBuildEvidence.ts   # re-make vendor/buildEvidence.ts from .cache/membrane-app
```

At `tier = raw`, `src/calibration/vendor/buildEvidence.ts` (membrane-app's `scripts/build-evidence.ts` @ `28c674d1`,
adapted in its file paths and imports only, plus an additive capture of the unrounded rows) re-runs the census on the
owner's files, and `src/calibration/rawCensus.ts` ports the census input stage onto the typed loaders and walks every
row through census_compat. The verdict is the spec's tier = raw rule (categorical fields exact, USD within 1e-9
relative of the unrounded re-run); the literal ±0.005 USD rule against the published cents is reported beside it. At
`tier = committed` the verdict is the rounding-envelope rule (the committed files round the inputs too), with the
literal verdict in each row's `result`.

The EV-1 census `replays` and `positions` are built on the raw inputs (`src/replay/e1.ts` `E1_REPLAY_INPUT_TIER = 'raw'`,
since 0.2.2; owner instruction 2026-10-05): `rawCensus.ts` rebuilds each account from the owner's files, unrounded, in
evidence.json's cohort order, and every census_compat replay row equals evidence.json (counts and sale minute exactly,
USD to the published cent; MANIFEST `validations.e1_census_parity`). The committed rebuild is kept only for the
tier = committed hypotheses rows; MANIFEST `validations.e1_tier_change` records what moved from 0.2.1 (two Arbitrum
accounts whose health factor evidence.json rounds to 1.000000 rejoin the included set) and
`validations.e1_correction_buckets` splits the mechanism correction by the contract rule that produces it.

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
- One E1 input is recorded in source instead of `data/chain/`: the sUSDe/USDT Morpho market oracle's price() at every
  block 23,549,570–23,552,870 (`src/replay/e1morpho.ts` `E1M_BLOCK_READS`, run-length with the sha256 of the per-block
  series), so E1 Morpho breach and call times are exact to the block (spec §4.1). Re-read it with
  `NODE_USE_ENV_PROXY=1 node --experimental-strip-types src/sources/pull/e1/morphoBlockPrices.ts --oracle=0xe47e36457d0cf83a74ae1e45382b7a044f7abd99 --from=23549570 --to=23552870 --ts-from=23552571`;
  the build checks the runs against every pull-grid sample and every Liquidate's pre/post price.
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
**dropped** and the CSV holds the same rows (`MANIFEST.json` `tables.<name>.dropped_jsonl`; in 0.2.3: `replays` and
`hypotheses`).

| Table | Content |
| --- | --- |
| `events` | EV-1 … EV-4s with the chain-resolved blocks and times (EV-2 still estimated; the EV-3 end is the labeled 1 h fallback) |
| `venues` | E4: the two Morpho markets, bbqUSDC and the USDT MetaMorpho vault, the Pendle market, the Curve pool, the DV and the synthetic `CuratorVault`s; E3: the Core USDC/USDT reserves, steakUSDC, its DV and vaults; E1: the Morpho markets of the EV-1 USD-loop liquidations |
| `venue_state` | Per-block Morpho market and MetaMorpho walk rows (the walk is at stored totals, labeled), Pendle state with its depth curve, E3 reserve rows, and one reference row per synthetic CuratorVault / DV layer (the state a replay starts from) |
| `transmuter_state` | `TM-unbound`, `TM-launch-1` and `TM-launch-10` reference rows (E4 t0 and E3 start) |
| `oracle_paths` | The 7 E4 oracles on EV-4 (the pulled grid blocks) and EV-4s, one row per keeper tick; EV-3: the USDe/USD mid and its 1 h TWAP from the pulled Curve pool; EV-1: the sUSDe/USDT Morpho market oracle, price() at every block (`e1morpho.ts` `E1M_BLOCK_READS`) |
| `exit_curves` | What a DV request gets from each external venue over a window (§6.3 fill bounds for par venues; Pendle and Curve depth at 10/50/200 bps vs mid and NAV) |
| `positions` | The E4 t0 positions, the E3 start positions (pure loops clustered, mixed collateral labeled), the E1 census accounts and the E1 Morpho USD-loop positions. Wallets appear as salted hashes only |
| `replays` | Incumbent rows (E4: the observed `Liquidate` logs and the rule line; E3: the observed borrow index; E1 Morpho: the observed `Liquidate` logs), Membrane rows (one per member × latency × rate scenario × policy; a group whose runs, or the runs of its recall-ask siblings, read the held venue walk or a sale model is written twice, `bound = best` and `bound = worst`, §7.2), E1 census rows under `mechanism = spec` and `census_compat`, and the E1 Morpho counterparts (E = 0) |
| `hypotheses` | One row per tested cell with its clean-story verdict (§11), the policy counterfactuals (rung 7), and the gate 1 rows at `tier = committed` and `tier = raw` |

The build also writes `MANIFEST.json` (inputs and their provenance, the owner's files with their sha256,
`rpc_calls: 0`, row counts, proxy and bound counts, the grid, the proxy register, label counts, validations, verdict
counts per event and per gate 1 tier, and the remaining spec-change requests in `shared_schema_gaps`) and `RESULTS.md`
(rendered from the rows by `src/replay/results.ts`).

## How to change it

All modeling choices are named and exported constants. Change the constant, then run `npm run build` again. The
proxy register in `MANIFEST.json` lists each constant that an output depends on.

| To change | Edit |
| --- | --- |
| Which cells run (events, oracles, class/M points, LTV maps, legs, policies, size lines, fill bounds, Transmuter scenarios, rate scenarios, latencies) | `src/replay/grid.ts` `RELEASE_GRID`; E3: `src/replay/e3.ts` `E3_RELEASE_GRID`. `--grid=full` runs the factorial |
| The recall ask: recall_to_B sizing (owner direction 2026-10-05, not built), where it runs, the bound-pairing family | `src/membrane/engine.ts` `RECALL_TO_B_SIZING`, `recallToBTarget`; `src/replay/grid.ts` `WITH_RECALL_TO_B`, `RECALL_ASK_FAMILY`; `src/replay/e3.ts` `E3_POLICIES` |
| Rate scenarios (a-seed, a-track slope, MR-CARRY ova rate, the DV's yielding share), SALR and the calm gap | `src/replay/rates.ts` |
| External liquidity: the venue series, the held-state proxy side and its worst twin (`HELD_WORST_LIQUIDITY_USD`), exit curves | `src/replay/liquidity.ts`, `src/replay/exitCurves.ts` |
| The E4 inputs (venue, sale model and its worst-side Curve exit, incumbent lines, holding days) | `src/replay/e4.ts` |
| The E3 inputs (basket marks, the USDe TWAP and underlying rates, venues, ticks, sale proxy and its worst-side discount, the full-lock threshold) | `src/replay/e3.ts` |
| The oracle formulas, the ESA band, the capped-discount cap, the EV-4s ramp, the tick schedule | `src/replay/paths.ts` |
| The clean-story test and the hypothesis rows | `src/replay/score.ts` |
| Protocol parameters (liqFee, stipend, debt minimum, delay, window presets) | `src/membrane/params.ts`. Every value cites the contract |
| Keeper behaviour | `src/membrane/episode.ts` `KEEPER_RULES` |
| The E1 engine choices, and which census inputs the E1 replays use | `src/replay/e1.ts` (`E1_REPLAY_INPUT_TIER`) |
| The E1 Morpho screen (USD-loop lists beyond the spec's), class points, recorded start reads, the every-block oracle reads (`E1M_BLOCK_READS`; re-read with `src/sources/pull/e1/morphoBlockPrices.ts`), the Base debt basis (`E1M_DEBT_BASIS_AT_LIQUIDATION`) | `src/replay/e1morpho.ts` |
| Gate 1 tolerances and residual classes | `src/calibration/gate1.ts` (`COMMITTED_USD_TOL`, `RAW_REL_TOL`), `src/calibration/gate1Raw.ts` |
| The looper filter and cluster bands | `src/sources/clusters.ts` |
| Event anchors | `src/sources/events.ts` (`E4_CHAIN_ANCHORS`, `E3_CHAIN_ANCHORS`, `E1_CHAIN_ANCHORS`, `RESOLVED_EVENTS`) |
| When gzip is used, how numbers are formatted, when a JSONL is dropped | `src/replay/io.ts`, `src/replay/build.ts` `JSONL_DROP_ABOVE_BYTES` |

## Module map

| Path | What it does |
| --- | --- |
| `src/schema.ts` | §7.1 row types and `cellKey` (shared) |
| `src/common/contracts.ts` | The seams between modules: `Tick`, `PricePath`, `RecallVenue`, `SaleModel`, `MembraneConfig` (shared) |
| `src/sources/` | `chain.ts` (typed, verified loaders of `data/chain/`), `oct10.ts` and `oct10Morpho.ts` (typed, sha256-verified loaders of the owner's `inputs/oct10/` CSVs, bigint raw amounts), the pullers in `pull/` (`run-e4.ts`, `run-e3.ts`, `run-e1.ts`; `pull/e1/morphoBlockPrices.ts` reads one oracle's price() at every block), `blockRuns.ts` (the run-length form of a per-block series), the RPC client and cache (`rpc.ts`), `chainStore.ts`, the event registry, clustering, and the offline loaders (Wamia, membrane-app, kaskad) |
| `src/venues/` | External exit models: Aave, Morpho/MetaMorpho/Vault V2, Pendle, Curve, sUSDe cooldown, the §6.3 fill rule |
| `src/incumbents/` | Morpho Blue and Aave v3 liquidation (exact ports plus rule liquidators), SALR |
| `src/membrane/` | The Membrane engine: one keeper call (`engine.ts`), the keeper schedule (`episode.ts`), the synthetic `CuratorVault` and the Transmuter return leg |
| `src/calibration/` | Gate 1 against the oct10 census: `censusCompat.ts` (the census walk), `gate1.ts` (tier = committed), `rawCensus.ts` and `gate1Raw.ts` (tier = raw on `inputs/oct10/`), `oct10Crosscheck.ts` (the owner's files vs `data/chain/e1`); `vendor/` (the census engine and the adapted `buildEvidence.ts`, generated by `vendor/vendorBuildEvidence.ts`) |
| `src/replay/` | The integration: `paths.ts` (E4 oracles), `liquidity.ts`, `rates.ts`, `membraneRun.ts` (one counterpart replay and its rows), `e4.ts`, `e3.ts`, `e1.ts` (census rows on the raw inputs, gate 1 at both tiers, the mechanism buckets with their fee-free negative control), `e1morpho.ts` (E1 Morpho USD loops, MQ-7), `exitCurves.ts`, `grid.ts`, `score.ts`, `io.ts`, `results.ts`, `build.ts` (CLI) |
| `test/` | `<module>*.test.ts`, run by `npm test` |

## Sources and licences

The build reads these repositories from `.cache/`, pinned by `scripts/fetch-sources.sh`; `src/calibration/vendor/`
holds the copies named below. The owner's raw pull is committed under `inputs/oct10/` (`PROVENANCE.md`).

| Source | Commit | Licence | Used for |
| --- | --- | --- | --- |
| [HediKharouf0/Wamia](https://github.com/HediKharouf0/Wamia) | `f54a161e` | ISC (in `package.json`; the repo has no LICENSE file) | 0.1.0's E4 input; in 0.2.0 a cross-check of the chain's loopers and oracle (MANIFEST `validations.wamia_vs_chain`) |
| [mryavascann/kaskad](https://github.com/mryavascann/kaskad) (PR #11 head) | `ae1a3e57` | MIT (`LICENSE`, © 2026 Rıfat Buğra Yavaşcan and Marwa İpek) | E1 block anchors and liquidation cross-checks |
| [The-Membrane/membrane-app](https://github.com/The-Membrane/membrane-app) (`evm-migration`) | `28c674d1` | The owner's repository. It has no licence file at this commit | The E1 census (`evidence.json`, `prices-1m.json`) and gate 1 at both tiers |

`src/calibration/vendor/` holds verbatim copies of membrane-app's `curePath.ts` and `membrane.ts`, and an adapted
copy of its `scripts/build-evidence.ts` (`buildEvidence.ts`: file paths become text parameters, the imports point at
the vendored engine, and an additive capture keeps the unrounded rows; every other line is the source's). Each file
starts with an attribution header; `vendor/vendorBuildEvidence.ts` re-makes `buildEvidence.ts` from the pinned source
(sha256-checked), and a test checks the committed copy byte for byte.

Two code bases are in play, and every Membrane replay names the one it models in `return_leg`:

- **master** `32056e97`: the replay baseline.
- **carry** `236cdf97` (`origin/feat/curator-incentives-integration`): its return leg, bonds and rates only.

Protocol rules cite these two code bases by `file:line`. External protocols are cited as `repo@commit:path:line`.
