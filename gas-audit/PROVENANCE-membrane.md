# PROVENANCE — Membrane liquidation gas audit

Everything needed to re-run `test/gas-audit/MembraneLiquidateGas.t.sol` and get the
same numbers, plus every place where the measured stack still differs from what
`script/DeployFullSystem.s.sol` deploys.

Measured 2026-09-15.

## Toolchain

| | |
|---|---|
| forge | `1.5.1-stable`, commit `b0a9dd9ceda36f63e2326ce530c10e6916f4b8a2`, built 2025-12-22 |
| repo HEAD | `3203e8f5be0624ffc0cb6ec943c5096f4afc7a9d` ("Merge all outstanding branches into master") |
| worktree / branch | `.claude/worktrees/gas-audit-liquidation` on `test/liquidation-gas-audit` |
| working tree | `foundry.toml` modified (`fs_permissions` only); `gas-audit/` and `test/gas-audit/` untracked |

`forge config` for `[profile.default]` (the profile that compiles `contracts/` + `test/`):

| key | value |
|---|---|
| `solc` | `0.8.28` |
| `evm_version` | `prague` |
| `optimizer` | `true` |
| `optimizer_runs` | `200` |
| `via_ir` | `true` |
| `block_gas_limit` | `9999999999999` |
| `src` / `test` / `out` | `contracts` / `test` / `out` |
| `fs_permissions` | read-write `./gas-audit/results`, read-write `./snapshots` |

`via_ir = true` is load-bearing for the suite's ONE-WARP rule: it constant-folds
`block.timestamp` across repeated `vm.warp`, so a second time advance inside one
test body silently no-ops.

`dynamic_test_linking = true` means each test file is its own compilation unit.
A change to `test/gas-audit/MembraneLiquidateGas.t.sol` triggers a ~13-minute
via-IR recompile of that unit — budget for it.

## Commands

Run from the worktree root. Every command carries `--skip CuratorAprRate.t.sol`
(a pre-existing compile break on master, unrelated to this suite).

```sh
# 1. non-isolated
rm -f snapshots/membrane.json
ATTR_SUFFIX=-noisolate forge test --match-path 'test/gas-audit/*' \
  --skip CuratorAprRate.t.sol -vv 2>&1 | grep -E 'Suite result|FAIL|basefee|Error'
cp snapshots/membrane.json gas-audit/results/membrane-noisolate.json

# 2. isolated
rm -f snapshots/membrane.json
ATTR_SUFFIX=-isolate forge test --match-path 'test/gas-audit/*' \
  --skip CuratorAprRate.t.sol --isolate -vv 2>&1 | grep -E 'Suite result|FAIL|basefee|Error'
cp snapshots/membrane.json gas-audit/results/membrane-isolate.json

# 3. one trace per scenario (isolated), into gas-audit/results/
forge test --match-path 'test/gas-audit/*' --skip CuratorAprRate.t.sol \
  --match-test 'test_<scenario>\(' --isolate -vvvv \
  > gas-audit/results/trace-<scenario>-isolate.txt 2>&1

# 4. per-call line items off a trace
python3 gas-audit/tools/trace_items.py \
  gas-audit/results/trace-S2_bandBreach_steady-isolate.txt \
  --root 'Cdp::liquidate' --min 8000
```

`rm -f snapshots/membrane.json` before each run is NOT optional:
`vm.snapshotGasLastCall` MERGES into that file, so stale keys from a previous
scenario naming survive otherwise.

`--match-test` needs the trailing `\(`. A trailing `$` does not match, and a bare
name also selects the `test_attr_*` twin.

`ATTR_SUFFIX` is read by `GasAttribution._writeJson` and appended to the
attribution filename, so the isolate and non-isolate runs do not overwrite each
other's `attr-*.json`.

### Reading a primed trace — `--root` picks the WRONG frame by default

Because every `_steady` scenario runs `_prime()` first, its trace contains TWO
`Cdp::liquidate` root frames, and `trace_items.py --root 'Cdp::liquidate'` matches
the FIRST one — the prime, not the measured call. In
`trace-S2_bandBreach_steady-isolate.txt`:

```
line 155:  [1197302] Cdp::liquidate(1, 0x...7777)   <- the prime (virgin engine)
line 363:  [ 929960] Cdp::liquidate(2, 0x...1111)   <- THE MEASURED CALL
```

929,960 is exactly the `S2_bandBreach_steady` value in
`membrane-isolate.json`; 1,197,302 is the prime. The tool's `--root` is a regex
over `Contract::function` only and cannot discriminate on arguments, so slice the
file from the second root before running it:

```sh
{ echo "Traces:"; echo "  [0] MeasuredRoot::run()"; \
  sed -n '363,$p' gas-audit/results/trace-S2_bandBreach_steady-isolate.txt; } > /tmp/s2-measured.txt
python3 gas-audit/tools/trace_items.py /tmp/s2-measured.txt --root 'Cdp::liquidate' --min 8000
```

This is also the cheapest single-file demonstration of the steady-vs-virgin gap:
one trace, two liquidations through one engine, 1,197,302 then 929,960.

### S7e (Pendle-PT via the real `OracleTemplateFactory`) was NOT built

Out of time-box, not blocked on a discovered impossibility. The recipe is fully
worked out and is recorded here so the next pass is cheap:

* Build the S7d real-`Oracle` + real-`ChainlinkAdapter` chain first (it prices the
  PT's underlying denom).
* `new OracleTemplateFactory(address(realOracle), address(this))` — the factory's
  `oracle` is an immutable the adapter calls for the underlying leg
  (`Adapter4626Base.sol:177-186`), so it MUST be the real Oracle.
* `factory.registerTemplate(TemplateKind.ExpirySeries)` (factory-owner only).
* `vm.etch` `MockPendleOracle` at `0x5542be50420E88dd7D5B4a3D488FA6ED82F6DAc2` and
  re-seed `setRate(95e16)` / `setState(false, 0, true)` (etch does not run the
  constructor); `vm.etch` `MockFactory` at
  `0x3E6EBa46AbC5ab18ED95F6667d8B2fd4020E4637` and `setPT(ptMock, true)`.
* `SelectorMock ptMock` with `SEL_EXPIRY = block.timestamp + 10_000_000`,
  `SEL_ISEXPIRED = false`, `SEL_SY = SY_DUMMY`, `SEL_FACTORY = FACTORY_V6`;
  `MockPendleMarket.set(SY_DUMMY, ptMock, YT_DUMMY)`. All five mocks are in
  `test/ExpirySeriesAdapter.t.sol:15-149` and must be copied (they are declared
  in-file, not importable).
* `factory.setSeriesBandConfig(SY_DUMMY, {underlyingDenom: WETH, twapDuration: 3600,
  baselineRatePerSecWad: 2e9, maxImpliedRatePerSecWad: 1e10})`, then
  `factory.deployExpirySeries(address(market))` (permissionless).
* Authorise BOTH adapters through the SAME `StubOracleFactory` (an `Oracle` has
  one factory) and `setAdapterSource(PT_DENOM, adapter)`.
* Register PT_DENOM as a second collateral: `collateral.addAssetAtInstantiate(...)`
  with `onboarding_window_end == 0` (required, `Collateral.sol:184`),
  `cdp.registerSupplyCap`, `cdp.setAssetToken`, `queue.addQueue(PT_DENOM, 30, 1e24, ptToken)`,
  `engine.setCollateralToken(PT_DENOM, ptToken)` — the checklist
  `_onboardLaunchAsset` uses (`DeployFullSystem.s.sol:1021-1025`).
* Position shape: PT prices at `rate x underlying = 0.95 x 2000 = $1900`, so
  10 PT / 14,250 CDT reproduces the same 75% -> 84.27% LTV path as the WETH
  scenarios when WETH drops to 1780.
* `skip(1 days)` is safe: the band at `t = expiry - now` only narrows to exclude
  `0.95` after ~57.9 days.

Four independent failure surfaces (etch addresses, band config, factory
authorisation, second-collateral registration) against a ~13-minute via-IR
recompile per attempt is what pushed this past the box.

## Production-vs-fixture deviations that REMAIN

Deviations the suite CLOSED (`setCdtDenom`, `Collateral.discoOracle`, queue
`maxPremium = 30`, `bidThreshold = 1e24`, `setLiqDebtMinimum(2_000e18)`) are
described in the test's contract header. What follows is what is still different.

### Oracle

1. **The price feed is a one-SLOAD stub** (`RW_Oracle`,
   `test/RealWiringFixture.sol:36-55`) for S1 / S2 / S3 / S3b / S5 / S6 / S1r.
   That is the cheapest possible oracle and therefore the FLOOR of Membrane's
   oracle cost, not its production cost. S7b / S7c / S7d exist to price the
   difference; read the S7 numbers, not the S2 number, as "what an oracle read
   costs".
2. **The CDP's oracle is repointed by `vm.store`** for S7b/S7c/S7d
   (`CDP_ORACLE_SLOT = 34`). `Cdp.initialize` is one-shot and the fixture already
   spent it, and a CDP has exactly ONE oracle for every denom, so there is no
   in-contract way to swap it. The slot write is verified by reading
   `cdp.oracle()` back.
3. **S7d's `StubOracleFactory` is a double.** `Oracle.setAdapterSource`
   (`contracts/Oracle.sol:259-266`) only accepts an adapter that
   `IOracleTemplateFactory.isAdapter` approves, and the real
   `OracleTemplateFactory` has exactly two template kinds (`Erc4626Unwrap`,
   `ExpirySeries`) — there is NO Chainlink kind, so a real `ChainlinkAdapter` can
   never be authorised by the real factory today. The `Oracle` and the
   `ChainlinkAdapter` either side of that gate ARE the real contracts; only the
   authorisation boundary is stubbed.
4. **Chainlink feed freshness is re-stamped after the warp.** `_skipAccrual()`
   re-calls `agg.set(<same answer>, block.timestamp)` after `skip(1 days)` because
   the feeds carry a 3,600 s staleness window. The price does not move, only
   `updatedAt`.

### LtvDisco

5. **`Collateral.discoOracle` is wired by `vm.store`** (slot 7) to the real
   `LtvDisco`, matching `DeployFullSystem.s.sol:615`. `Collateral.initialize` is
   one-shot (`Collateral.sol:573-585`) and the fixture spent it with `address(0)`
   (`RealWiringFixture.sol:296`).
6. **The Disco leg is measured at its FLOOR.** With zero MBRN deposited,
   `LtvDisco.queryAverageLTV` early-returns 0 on its first SLOAD
   (`LtvDisco.sol:1701-1702`) and `Collateral.currentMaxLTV` falls back to
   `temp_ltv`. A production Disco with live deposits reads ~3 slots and returns a
   real LTV. Seeding deposits is NOT an option here: a fresh deposit makes
   `raw == totalVt`, so `queryAverageLTV` returns 100% clamped to
   `MAX_LTV_HARD_CAP = 9e17` (`contracts/lib/Constants.sol:23`), and the 75%-LTV
   position stops being liquidatable at all.

### Queue configuration

7. Matching production: `maxPremium = 30` (`LQ_MAX_PREMIUM`,
   `DeployFullSystem.s.sol:203`), `bidThreshold = 1e24` (`LQ_BID_THRESHOLD`,
   `:204`), `engine.setLiqDebtMinimum(2_000e18)` (`:439`).
8. Still differing: `waitingPeriod = 1 days` vs `LQ_WAITING_PERIOD_S = 60`
   (`:201`); `minimumBid = 1_000` wei vs `LQ_MIN_BID = 5e18` (`:202`);
   `maximumWaitingBids = 4` vs `LQ_MAX_WAITING_BIDS = 5000` (`:203`). None of
   these is on the measured path — every seeded bid is far below the 1e24
   threshold and therefore immediately active, so no scenario enters the
   waiting-bid machinery.

### CDP / Debt parameters

9. `cp.debtMinimum = 1` in the fixture vs `DEBT_MINIMUM = 20e18`
   (`DeployFullSystem.s.sol:192`).
10. `baseInterestRate = 1e17` (10%/yr) in the fixture vs
    `BASE_INTEREST_RATE = 3e16` (3%/yr) (`:193`). The fixture picks the higher
    rate so a short `skip` accrues visible revenue; it changes the SIZE of the
    interest booked inside the measurement window, not the slots touched.
11. `liqFee = 1e16`, `affiliateFeeMax = 1e16`, `liquidationStatLimit = 100`,
    `maxAdaptiveRate = 2e18`, `LIQUIDATION_DELAY_S = 8 hours` all MATCH the
    deploy script at this HEAD.

### Organs not deployed / not wired

12. The fixture deliberately does not deploy Acquisition, Staking, Governance,
    PointsSystem or the curator layer. `engine.initialize` passes
    `debtAuction = address(0)` and `transmuterAssign = address(0)`.
13. `usdc` is a plain `MembraneToken` standing in for the Transmuter's paired
    asset. In production that is an external token anyway — and
    `DeployFullSystem.s.sol:396` actually passes `IERC20(address(0))`, which
    disables `transmute` entirely, so the fixture is MORE wired than the script
    here, not less.
14. `RW_DiscoLtv` (`RealWiringFixture.sol:57-67`) is declared by the fixture but
    is NOT on this suite's measured path — the real `LtvDisco` is wired instead
    (deviation 5).

### Measurement framing

15. **`--isolate` sets `block.basefee = 0` inside the measured call.** MEASURED by
    `test_probe_basefee`: without `--isolate` the value seen inside a top-level
    external call is `5000000000`; with `--isolate` it is `0`, while the test
    body still reads `5000000000` in both modes. Consequences: the repay-size
    chunk floor is PINNED against this (`setLiqDebtMinimum(2_000e18)` exceeds the
    5-gwei stipend floor of `50 x 20e18 = 1,000` CDT, so `max(...)` is 2,000 CDT
    in both modes) — but the keeper GAS-STIPEND FEE LEG
    (`LiquidationEngine.sol:1534`) is basefee-linear and is therefore ZERO in the
    isolate run. Read every isolate number as excluding that leg.
16. **`_prime()` uses the forced-full-close shape**, not the partial shape: a
    0.5 WETH / 750 CDT position below the 2,000-CDT floor, draining a 750-CDT
    tier-0 bid to exactly zero. The obvious alternative — a full-size position
    against a deliberately undersized bid, relying on the shortfall branch to
    drain the tier — REVERTS with
    `PositionUnsolventPostOp(1, 11000e18, 9636.99e18)`: the engine seizes
    collateral for the full intended chunk but repays only what the queue funded,
    so the throwaway position ends underwater and the post-op solvency guard
    rejects the liquidation. A shortfall can never be used to drain a tier.
17. **Every liquidation contains 6 reverted call frames** (30 for the N5 batch,
    i.e. 6 per position) — see `revertedCalls` in the attribution JSON. Their
    storage effects are rolled back but the caller still paid for them; they are
    included in every headline number in the table.
