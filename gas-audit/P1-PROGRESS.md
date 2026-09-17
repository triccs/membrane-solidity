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
| D2 | done | done | done | done | done | done | done | see below |
| D10 | done | done | done | done | done | done | done | see below |
| D14 | done | done | done | done | done | done | done | see below |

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

---

## D2 — delete `Cdp.repayPropagation` (write-only state)

### Reader sweep (done before editing)

`grep -rn "repayPropagation|LiquidationPropagation"` over `contracts/ test/ script/`:
the ONLY non-comment hits for `repayPropagation` were `Cdp.sol:410` (the
declaration), `Cdp.sol:2072-2078` (the write) and `Cdp.sol:2186` (the clear).
Zero readers in `contracts/`, `contracts/invariants/`, `contracts/lens/`,
`script/` or `test/`. `LiquidationEngine.LiquidationPropagation` is a DIFFERENT,
memory-only struct and is untouched.
GAS_DECISIONS notes the membrane-app ABI file lists the `repayPropagation()`
getter with no functional use — that is the one off-repo consumer.

### Results

**Sizes** — Cdp **54,518 → 54,297 B (−221)**, i.e. it SHRANK (the size gate on
Cdp is satisfied). LiquidationEngine 21,538, Debt 7,199, LiqQueue 21,881,
LiquidationEscrow 3,057, LqProfileRegistry 20,468 — all unchanged from D1.

**ABI** (`abi-Cdp-{before,after}-P1-D2.json`, 255 → 254 entries). Delta is
exactly ONE removal and nothing else: `function repayPropagation()`.

**Storage layout** — `repayPropagation` occupied 5 slots (`targetOwner`,
`targetPositionId`, `caller`, `totalRepaid`, `active`), so every Cdp slot
declared after it shifts DOWN by five (`oracle` 34 → 29 is the one the suite
depends on; see the test edit). Slots 0-11, including
`freezeTimer` (slot 4, hard-coded by `test/Cdp.t.sol`), are unmoved. No proxy
or upgrade path exists.

**Gas** — `--isolate`, `membrane-isolate-P1-D2.json` vs `…-P1-D1.json`:

| scenario | P1-D1 | P1-D2 | Δ | vs N3 baseline |
|---|---:|---:|---:|---:|
| **S2 bandBreach steady** | 662,730 | **645,596** | **−17,134** | −113,690 |
| **S2 steady fee0** | 645,939 | **628,805** | **−17,134** | −113,690 |
| **S1r registryWired steady** | 711,679 | **694,545** | **−17,134** | −113,690 |
| **S1r steady fee0** | 694,888 | **677,754** | **−17,134** | −113,690 |
| S1 timerExpiry steady | 733,514 | 721,980 | −11,534 | −127,990 |
| S2 virgin | 966,914 | 895,680 | −71,234 | −184,890 |
| S3 3slots virgin | 1,187,889 | 1,116,655 | −71,234 | −184,890 |
| S3b walk30 virgin | 980,898 | 909,664 | −71,234 | −184,890 |
| S5 smallPosition steady | 631,398 | 614,263 | −17,135 | −113,691 |
| S6 batch N1 / N5 / N20 | 687,242 / 1,924,766 / 6,749,940 | 667,308 / 1,899,496 / 6,520,144 | −19,934 / −25,270 / −229,796 | |
| S7b / S7c / S7d | 671,270 / 683,817 / 722,752 | 654,136 / 666,683 / 705,618 | −17,134 ea | |
| C0 / C1 controls | 21,191 / 4,057 | 21,191 / 4,057 | **0** | 0 |

−17,134 against the slot map's −16,800 estimate for C2. The virgin figure is
four times larger because on a virgin CDP all five slots are `0→x`.

**REFUNDS MOVE, and that is expected**: the `active` flag was written `true`
then cleared to `false` inside the same transaction, which earned an EIP-3529
`x→0` refund. Removing the pair removes the refund: 93,600 → 73,700 on the
steady scenarios (−19,900 everywhere). The `--isolate` snapshot is ALREADY net,
so this is fully priced in the −17,134 above; the gross saving was −37,034.
This is the only trace-visible difference besides the gas readout itself.

**Suites** — full run: **4,171 passed / 9 failed / 3 skipped**, byte-identical
to D1 and to the documented pre-existing set. **No test assertion was edited.**
One test CONSTANT changed (see the commit body): `CDP_ORACLE_SLOT` 34 → 29 in
`test/gas-audit/MembraneLiquidateGas.t.sol`, forced by the 5-slot shift.

**Traces** — `S2` 507 lines / `S1r` 592 lines vs `-P1-D1` with gas stripped:
the only differing lines are the harness's gas-measurement return, its
`(balance, gas, 0, refund, balance)` tuple and the `snapshotValue` refund
argument (93,600 → 73,700). Every call target, argument, `emit` and protocol
return value identical.

**Deploy sims** — both print "Script ran successfully".

---

## D10 — no `_checkInvariants()` on `Debt.decreaseOutstanding`

### The claim, verified predicate by predicate

`decreaseOutstanding(amount)` is `onlyCdp`, returns early on `amount == 0`, and
mutates EXACTLY ONE field — `_basket.cdt_minted` — and only downwards
(`CdpInternal.satSub`). Against `contracts/invariants/DebtInvariants.sol` and
the snapshot `Debt._checkInvariants()` builds (`Debt.sol:531-545`):

| predicate | reads | can a monotone decrease of `cdt_minted` newly violate it? |
|---|---|---|
| `inv_debt_under_cap` | `cdt_minted`, `debt_cap` | **No.** `debt_cap` is untouched and `cdt_minted` only falls, so the predicate moves TOWARDS satisfaction. |
| `inv_interest_rate_capped` | `base_interest_rate` | **No** — config-only, not read or written here. Enforced in the constructor and `_applyConfigChange`. |
| `inv_borrow_limit_pct_capped` | `borrow_limit_pct` | **No** — same. |
| `inv_minted_in_window_under_quota` | `borrowWindow.minted_in_window`, `_windowQuota()` | **No.** `minted_in_window` is untouched (this path deliberately does not move the daily window). `_windowQuota()` (`Debt.sol:570-584`) reads `borrowWindow.minted_at_window_start`, `_basket.borrow_limit_pct` and, on the zero-start carve-out, `_basket.debt_cap`. `cdt_minted` is NOT an input to either side of the comparison, so shrinking it cannot shrink the bound. **This was the only predicate that needed real checking** — a quota defined as a percentage of outstanding debt WOULD have been newly violable. It is a percentage of `minted_at_window_start`. |
| `inv_window_wellformed` | `borrowWindow.window_start` | **No** — `window_start <= window_start + DAILY_WINDOW_S`, untouched. |
| `inv_no_unilateral_capital_loss_path_DBT` | conjunction of the first three | **No** — inherits their argument. |

None is kept. The precedent is in the same file: `recordAccruedInterest`
(`:299-307`) and `settleRevenue` (`:331-332`) already skip the check with the
same "not an input to any Debt invariant" reasoning. **Mint-side checks are
untouched** — `mintBorrow`, `_applyConfigChange` and the admin setters all
still call `_checkInvariants()`.

### Results

**Sizes** — Debt **7,199 → 7,193 B (−6)**. Cdp 54,297, LiquidationEngine
21,538, LiqQueue 21,881, LiquidationEscrow 3,057, LqProfileRegistry 20,468 —
all unchanged.

**ABI** — `abi-Debt-{before,after}-P1-D10.json`, 84 entries each, **byte-identical
after `jq -S`**. No ABI change at all (the removal is an internal call).

**Storage layout** — unchanged (nothing declared or removed).

**Gas** — `--isolate`, `membrane-isolate-P1-D10.json` vs `…-P1-D2.json`.
**No refund changed on any scenario.**

| scenario | P1-D2 | P1-D10 | Δ | vs N3 baseline |
|---|---:|---:|---:|---:|
| **S2 bandBreach steady** | 645,596 | **633,855** | **−11,741** | −125,431 |
| **S2 steady fee0** | 628,805 | **617,064** | **−11,741** | −125,431 |
| **S1r registryWired steady** | 694,545 | **682,804** | **−11,741** | −125,431 |
| **S1r steady fee0** | 677,754 | **666,013** | **−11,741** | −125,431 |
| S1 timerExpiry steady | 721,980 | 710,239 | −11,741 | −139,731 |
| S2 virgin | 895,680 | 883,939 | −11,741 | −196,631 |
| S3 3slots virgin | 1,116,655 | 1,104,914 | −11,741 | −196,631 |
| S3b walk30 virgin | 909,664 | 897,923 | −11,741 | −196,631 |
| S5 smallPosition steady | 614,263 | 602,522 | −11,741 | −125,432 |
| S6 batch N1 / N5 / N20 | 667,308 / 1,899,496 / 6,520,144 | 655,567 / 1,880,791 / 6,475,324 | −11,741 / −18,705 / −44,820 | |
| S7b / S7c / S7d | 654,136 / 666,683 / 705,618 | 642,395 / 654,942 / 693,877 | −11,741 ea | |
| C0 / C1 controls | 21,191 / 4,057 | 21,191 / 4,057 | **0** | 0 |

Against the slot map's −12,600 estimate for C5. The batch scenarios gain LESS
per position than the single ones because Debt's config slots are cold only
once per transaction — the saving is the cold-read saving, not a per-entry one.

**Suites** — full run: **4,171 passed / 9 failed / 3 skipped**, identical to D1
and D2 and to the documented pre-existing set. **Zero test edits** — no test in
the repo asserts a `Debt` invariant revert (`grep -rn "InvariantViolation_inv_"
test/` returns nothing), and the Foundry invariant suite checks the predicates
itself after each call rather than relying on the in-contract guard, so its
coverage is unaffected.

**Traces** — `S2` / `S1r` vs `-P1-D2` with gas stripped: the ONLY differing
lines are the harness's gas-measurement return and its `(balance, gas, 0,
refund, balance)` tuple. **Refund 73,700 in both.**

**Deploy sims** — both print "Script ran successfully".

---

## D14 — explicit admin bounds + pack the engine's hot config

### Design

Three fields had NO upper bound at all, which is exactly why the shipped
behaviour-neutral batch (N2/C6) could pack only `liqFee`: narrowing an unbounded
field would silently truncate an admin value. D14 adds the bound FIRST, then
packs, mirroring the shipped `{feeExtractor, _liqFee uint96}` pattern:

| field | new store | rides in the slot of | new bound | write paths bounded |
|---|---|---|---|---|
| `residualDustValue` | `uint96 _residualDustValue` | `liqQueue` (slot 10, off 20) | `type(uint96).max` | `setResidualDustValue` |
| `liqDebtMinimum` | `uint96 _liqDebtMinimum` | `positionView` (slot 14, off 20) | `type(uint96).max` | `setLiqDebtMinimum` |
| `liquidationDelay` | `uint64 _liquidationDelay` | `protocolFeeRecipient` (slot 19, off 20) | `type(uint64).max` | constructor **and** `_applyConfigChange("le.liquidation_delay")` |

One new error serves all three: `ConfigValueAboveCap(uint256 value, uint256 cap)`.
The existing `> 0` floor on the delay is unchanged. Constructor defaults
(`RESIDUAL_DUST_VALUE = 1e18`, `DEBT_MINIMUM = 100e18`) are code-fixed constants
far below `type(uint96).max` (7.9e28), so they need no runtime check.
Each field keeps an explicit `external view returns (uint256)` getter with the
same name, return type and mutability the auto-getter had.

### Results

**Sizes** — LiquidationEngine **21,538 → 21,784 B (+246)**, ceiling 22,500 →
**716 B of headroom**. Still 467 B BELOW where the engine started this branch
(22,251). Cdp 54,297, Debt 7,193, LiqQueue 21,881, LiquidationEscrow 3,057,
LqProfileRegistry 20,468 — unchanged.

**ABI** (`abi-LiquidationEngine-{before,after}-P1-D14.json`, 115 → 116). Compared
on full signatures (name + input types + output types + mutability), the delta is
exactly ONE addition and nothing else: `error ConfigValueAboveCap(uint256,uint256)`.
`liqDebtMinimum()`, `residualDustValue()` and `liquidationDelay()` are unchanged
`uint256`-returning `view` functions.

**Storage layout** (`forge inspect`) — packing confirmed:

```
liqQueue              slot 10 off 0  (20)   _residualDustValue  slot 10 off 20 (12)
positionView          slot 14 off 0  (20)   _liqDebtMinimum     slot 14 off 20 (12)
feeExtractor          slot 16 off 0  (20)   _liqFee             slot 16 off 20 (12)   [unchanged, shipped C6]
protocolFeeRecipient  slot 19 off 0  (20)   _liquidationDelay   slot 19 off 20  (8)
```

Slots 0-19 are unmoved — including slot 16, which
`test/gas-audit/MembraneLiquidateGas.t.sol` hard-codes as
`ENGINE_FEE_EXTRACTOR_LIQFEE_SLOT` for the fee0 scenarios. The three `uint256`
declarations are gone, so the four variables after them shift DOWN by three:
`creditDenom` 22→20, `_timers` 24→21, `_instantMode` 25→22,
`lastLiquidationTimestampForAsset` 26→23. Nothing in `test/` or `script/` pokes
those. No proxy or upgrade path exists (same caveat the shipped `1bc4d5f4`
carried).

**Gas** — `--isolate`, `membrane-isolate-P1-D14.json` vs `…-P1-D10.json`.
**No refund changed on any scenario.**

| scenario | P1-D10 | P1-D14 | Δ |
|---|---:|---:|---:|
| **S2 bandBreach steady** | 633,855 | **629,870** | **−3,985** |
| **S2 steady fee0** | 617,064 | **613,079** | **−3,985** |
| **S1r registryWired steady** | 682,804 | **678,819** | **−3,985** |
| **S1r steady fee0** | 666,013 | **662,028** | **−3,985** |
| S1 timerExpiry steady | 710,239 | 704,264 | −5,975 (the delay field is read 4× on this lane) |
| S2 virgin / S3 / S3b | 883,939 / 1,104,914 / 897,923 | 879,954 / 1,100,929 / 893,938 | −3,985 ea |
| S5 smallPosition steady | 602,522 | 598,537 | −3,985 |
| S6 batch N1 / N5 / N20 | 655,567 / 1,880,791 / 6,475,324 | 651,582 / 1,876,866 / 6,471,624 | −3,985 / −3,925 / −3,700 |
| S7b / S7c / S7d | 642,395 / 654,942 / 693,877 | 638,410 / 650,957 / 689,892 | −3,985 ea |
| C0 / C1 controls | 21,191 / 4,057 | 21,191 / 4,057 | **0** |

Against GAS_DECISIONS' −6,300 estimate. The gap is the shipped `_liqFee` pack
(N2/C6, −2,065) already having taken its share of the same saving: D14 collects
what remains of C6's 9-slot → 5-slot plan. Batch scenarios gain the same amount
ONCE per transaction, not per position, because the config slots go cold once.

**Suites** — full run: **4,179 passed / 9 failed / 3 skipped** (4,191 total).
Same 9 pre-existing failures. Total moves 4,183 → 4,191 = **+8**, exactly the
eight NEW tests listed in the commit body. No existing assertion was changed.

**Traces** — `S2` / `S1r` vs `-P1-D10` with gas stripped: the ONLY differing
lines are the harness's gas-measurement return and its `(balance, gas, 0,
refund, balance)` tuple. **Refund 73,700 in both.**

**Deploy sims** — both print "Script ran successfully".

---

## Cumulative, all four items, against the N3 baseline

| scenario | N3 | after D14 | Δ | % |
|---|---:|---:|---:|---:|
| **S2 bandBreach steady** | 759,286 | **629,870** | **−129,416** | **−17.04%** |
| **S2 steady fee0** (owner-ruled production fee) | 742,495 | **613,079** | **−129,416** | **−17.43%** |
| **S1r registryWired steady** | 808,235 | **678,819** | **−129,416** | **−16.01%** |
| **S1r steady fee0** (production shape) | 791,444 | **662,028** | **−129,416** | **−16.35%** |
| S1 timerExpiry steady | 849,970 | 704,264 | −145,706 | −17.14% |
| S2 virgin | 1,080,570 | 879,954 | −200,616 | −18.57% |
| S6 batch N20 | 8,405,344 | 6,471,624 | −1,933,720 | −23.01% |
| C0 / C1 controls | 21,191 / 4,057 | 21,191 / 4,057 | 0 | 0 |

Per item on S2 steady: D1 −96,556 · D2 −17,134 · D10 −11,741 · D14 −3,985.
After the ring wraps (past a deployment's first 500 liquidations) D1 drops to
about −26,000 from the slot model, so the long-run total is about **−58,900**.

Sizes across the four items: LiquidationEngine 22,251 → 21,784 (**−467**),
Cdp 54,518 → 54,297 (**−221**), Debt 7,199 → 7,193 (**−6**); LiqQueue,
LiquidationEscrow and LqProfileRegistry byte-identical throughout.

---

## Applying the ruling — revert order matters for D1 only

Each commit was tested for standalone reversibility from the branch tip
(`git show <sha> -- contracts/ test/ specs/ | git apply --check -R -`, then a
real `git revert -n` for the one that failed):

| commit | item | reverts cleanly from the tip? |
|---|---|---|
| `8033e708` | D1 | **one trivial conflict** — see below |
| `ebd50b1f` | D2 | yes |
| `88be52b0` | D10 | yes |
| `17a59f67` | D14 | yes |

D1's conflict is **purely textual and has no logical component**: D1 replaced
the `StatOutOfBounds` error declaration with a removal comment, and D14 later
inserted `error ConfigValueAboveCap(uint256,uint256)` on the line immediately
above it, so `git revert 8033e708` from the tip reports one conflict hunk in
`contracts/LiquidationEngine.sol`'s error block (plus the same kind of
adjacency in the `specs/verbose/01-credit-core.md` engine table). The
resolution is to keep BOTH — restore `StatOutOfBounds`, keep
`ConfigValueAboveCap`. Nothing in D14 depends on D1, and reverting D1 after
resolving leaves D2/D10/D14 intact. Reverting D1 BEFORE D14 (or reverting D14
first) is conflict-free.

## Environment notes for the next session

- A fresh `forge build` here takes 25-40 minutes (via-IR, `Cdp` dominates).
  **Batch every source edit for an item before building** — this session paid an
  extra full rebuild for D2 because a hard-coded test slot constant was found
  after the first build.
- `forge inspect <C> storageLayout` INVALIDATES the build cache: running it
  between a build and a `forge test` forces a full recompile. Run it last, or
  budget for it.
- Free space on the Data volume fell from 2.8 GiB to 1.8 GiB across the session
  (98% full). N2 lost an hour to a solc OOM-kill at 100%; watch it.
- A full `forge test` run OVERWRITES the un-suffixed
  `gas-audit/results/attr-*.json` and `slots-*.jsonl` baselines (the `test_attr_*`
  twins write them when `ATTR_SUFFIX` is unset). Restore them with
  `git checkout -- gas-audit/results/...` after every full-suite run — this
  session did so after each item.
