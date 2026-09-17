# P1 — behaviour-CHANGING proposals, one commit per item (owner ruling pending)

Worktree `.claude/worktrees/gas-audit-liquidation`, branch
`proposal/liquidation-gas-behavioral`, cut from `7911dfa5` (tip of
`feat/liquidation-gas-neutral`).

**Nothing on this branch is merged.** Each item is its own commit, independently
revertible, and must not depend on a later item. Items change behaviour ON
PURPOSE; every edited or removed test assertion is listed in its commit body.

Items, in order: **D1** engine `_stats` ring · **D2** `Cdp.repayPropagation` ·
**D10** `Debt.decreaseOutstanding` invariant gate · **D14** engine admin bounds +
packing.

Baseline for gas: `gas-audit/results/membrane-isolate-N3.json`
(S2 steady 759,286 · S2 steady fee0 742,495 · S1r steady 808,235 ·
S1r steady fee0 791,444). The `--isolate` snapshot is ALREADY net of EIP-3529
refunds — never subtract `__refund` from it.

## Status

| item | code | build/sizes | ABI | suites | traces | gas | deploy sims | commit |
|---|---|---|---|---|---|---|---|---|
| D1 | done | done | done | done | done | done | done | see below |
| D2 | — | — | — | — | — | — | — | — |
| D10 | — | — | — | — | — | — | — | — |
| D14 | — | — | — | — | — | — | — | — |

## Environment notes

- Every `forge` command needs `--skip CuratorAprRate.t.sol`. ONE forge process at
  a time, foreground, long timeouts.
- A fresh worktree checkout invalidates the solc cache: the first
  `forge build --sizes` here took ~35 min. Budget one build per item.
- Data volume was at 2.8 GiB free at session start (N2 lost an hour to a
  solc OOM-kill at 100% full). Re-check before each build.

## D1 — stop persisting the engine `_stats` ring

### Reader sweep (done before editing)

`grep -rn "statsLength|statAt|LIQUIDATION_STATS_CAP|_statsHead|StatsAppended|_appendStat|LiquidationStat"`
over `contracts/ test/ script/`:

- **No on-chain reader.** Nothing in `contracts/` (including `contracts/lens/`)
  and nothing in `script/` calls `statsLength()` / `statAt()` or touches
  `_stats` / `_statsHead` outside `LiquidationEngine.sol` itself.
- `contracts/invariants/LiquidationEngineInvariants.sol:64`
  `inv_stats_capped(uint256 statsLength, Config c)` is `internal pure` and takes
  the length as an ARGUMENT; the engine has no runtime `_checkInvariants` call
  (stated at `LiquidationEngine.sol:185` and confirmed: zero callers of
  `inv_stats_capped` in `contracts/`). The only feeder was the Foundry suite.
  The library function is LEFT IN PLACE.
- `contracts/Cdp.sol:4569` `inv_liquidation_stats_capped(liquidationStatsLength, c)`
  is Cdp's OWN counter — untouched by this item.
- `lastLiquidationTimestampForAsset` is a separate mapping read on-chain by
  `LtvDisco.completeUnstake` — untouched.

Test readers (all edited, see the commit body): `test/LiquidationEngine.t.sol`,
`test/Stream4/PartialLiquidation.t.sol`, `test/Stream4/VenueRecall.t.sol`,
`test/integration/LiquidationLockoutIntegration.t.sol`,
`test/invariants/LiquidationEngineInvariants.t.sol`.

### Results

**Sizes** (real `forge build --sizes --skip CuratorAprRate.t.sol`)

| contract | before | after | Δ |
|---|---:|---:|---:|
| **LiquidationEngine** | 22,251 | **21,538** | **−713** |
| Cdp | 54,518 | 54,518 | 0 |
| Debt | 7,199 | 7,199 | 0 |
| LiqQueue | 21,881 | 21,881 | 0 |
| LiquidationEscrow | 3,057 | 3,057 | 0 |
| LqProfileRegistry | 20,468 | 20,468 | 0 |

`audit/size-baseline.txt` NOT touched: the engine SHRANK, and its baseline line
is part of the known-stale pair in GAS_DECISIONS P2 (still stale by +370 B
instead of +1,083 B after this item).

**Storage layout** — `_stats` (slot 27) and `_statsHead` (slot 28) were the LAST
two state variables, so slots 0-26 are byte-identical and nothing shifts.

**ABI** (`abi-LiquidationEngine-{before,after}-P1-D1.json`, 118 → 115 entries).
Delta is exactly three REMOVALS, nothing added or changed:
`function statsLength()`, `function statAt(uint256)`,
`error StatOutOfBounds(uint256,uint256)`.

**Gas** — `--isolate`, `membrane-isolate-P1-D1.json` vs `…-N3.json`
(already net of refunds; refunds unchanged on every scenario except S6 N20,
where the EIP-3529 gasUsed/5 cap binds lower: 1,872,000 → 1,687,484).

| scenario | N3 | P1-D1 | Δ | % |
|---|---:|---:|---:|---:|
| **S2 bandBreach steady** | 759,286 | **662,730** | **−96,556** | −12.72% |
| **S2 steady fee0** | 742,495 | **645,939** | **−96,556** | −13.00% |
| **S1r registryWired steady** | 808,235 | **711,679** | **−96,556** | −11.95% |
| **S1r steady fee0** | 791,444 | **694,888** | **−96,556** | −12.20% |
| S1 timerExpiry steady | 849,970 | 733,514 | −116,456 | −13.70% |
| S2 virgin | 1,080,570 | 966,914 | −113,656 | −10.52% |
| S3 3slots virgin | 1,301,545 | 1,187,889 | −113,656 | −8.73% |
| S3b walk30 virgin | 1,094,554 | 980,898 | −113,656 | −10.38% |
| S5 smallPosition steady | 727,954 | 631,398 | −96,556 | −13.26% |
| S6 batch N1 / N5 / N20 | 783,798 / 2,388,346 / 8,405,344 | 687,242 / 1,924,766 / 6,749,940 | −96,556 / −463,580 / −1,655,404 | |
| S7b / S7c / S7d | 767,826 / 780,373 / 819,308 | 671,270 / 683,817 / 722,752 | −96,556 ea | ≈−12% |
| C0 / C1 controls | 21,191 / 4,057 | 21,191 / 4,057 | **0** | 0 |

Regimes, and why the headline number is the LARGE one: the gas suite's steady
scenarios prime with exactly ONE prior liquidation, so `_stats.length == 1`
and the measured call took the `push` branch — 4 element slots + the length
slot at `0→x`. That is the **first-500 regime** and it is what −96,556 prices.
Virgin scenarios save more (−113,656) because on a virgin engine the length
slot itself is also a fresh `0→x`. S1 saves −116,456 because the timer-expiry
path appends on both the arm and the expiry pass.
**Post-wrap figure (from the slot model, not measurable in this suite):** once
the ring has 500 entries every append is `x→y` on 4 already-dirty element
slots plus the `_statsHead` write — the slot map prices that at **≈−26,000**
per liquidation. The owner should read D1 as −96.6k for a deployment's first
500 liquidations and ≈−26k thereafter.

**Suites** — full run, `forge test --skip CuratorAprRate.t.sol`:
**4,171 passed / 9 failed / 3 skipped** (4,183 total). The 9 failures are the
documented PRE-EXISTING set (8 × `UsdcBlacklistAuction`
`AssetTokenAlreadyWired(USDC)` + 1 × `CoverageContainmentInvariants::
test_handlerReachesRealCoverage_andIsBlockedOnTheDV`), byte-identical to the
set N3 recorded. Total test count moves 4,185 → 4,183 = **−2**, which is
exactly the accounting of the edits below (−2 tests, −1 invariant, +1 test).

**Traces** — `S2` 507 lines and `S1r` 592 lines against their `-N3`
counterparts with bracketed gas / `gas:` / wall-clock stripped: in BOTH, the
only differing lines are the harness's own gas-measurement return and its
`(balance, gas, 0, refund, balance)` tuple. **Refund 93,600 in both.** Every
call target, function, argument, `emit` (including `StatsAppended`) and
protocol return value is identical.

**Deploy sims** — `DeployLiquidationCore.s.sol` and `DeployFullSystem.s.sol`
both print "Script ran successfully".
