# N2 — config/session batch — SHIPPED: C4 + C6 + T1, S1r −32,721 / S2 −2,065

Worktree `.claude/worktrees/gas-audit-liquidation`, branch `feat/liquidation-gas-neutral`,
base `076fbce7` (N1 committed). HARD RULE: no functional behaviour change. **Do NOT commit.**

Items: **C4** (registry draw session → EIP-1153), **C6** (engine config packing), **T1** (fee0
gas scenarios, test-only).

---

## C4 — `LqProfileRegistry` draw session → transient storage

### Preconditions (all verified before editing)

1. **No public/external getter, no external reader.** `_drawV`, `_drawP`, `_drawAsset`,
   `_drawPremium`, `_drawOpen` are all `internal` (`LqProfileRegistry.sol:1070-1074`), so
   solc generates no auto-getter, and no hand-written view returns them (the `Leg book —
   views` block `:1676-1737` exposes `biddingPrincipalOf`, `biddingEscrowTotalOf`,
   `legBidOf`, `legBidCount`, `legPending`, `legBidAt`, `legSlotTotal`, `legCountOf` —
   none touches a draw var).
2. **No other contract, lens, script or test references them.**
   `grep -rn "_drawV|_drawP|_drawAsset|_drawPremium|_drawOpen" contracts test script
   --include="*.sol"` returns **only** `contracts/LqProfileRegistry.sol`. Zero hits
   elsewhere.
3. **The session cannot span transactions.** It is opened at `:1476-1480` (top of
   `legConsume`, `external onlyLiquidator`) and closed at `:1611-1613` (bottom of
   `legCredit`, `external onlyLiquidator`). `legCredit` reverts `NoOpenDraw()` at `:1608`
   unless `_drawOpen && asset == _drawAsset && premium == _drawPremium`. Both are called
   from the queue's slot walk inside one `LiqQueue.liquidate` call chain.
4. **Every read/write site is inside that window.** Complete site list (nothing else in
   the file touches them):
   - open: `:1476-1480`
   - `_fillLeg` (called only from `legConsume` `:1509`, `:1513`): picks the array `:1546`,
     pushes `:1548`, writes `:1591`
   - close/read: `:1608-1613`, `_creditLeg` reads `drawn.length`/`drawn[i]` `:1622-1634`
     (called only from `legCredit` `:1609-1610`)
5. **Nothing shifts in storage.** `_drawOpen` (`:1074`) is the **last state variable in the
   contract** — everything after `:1074` is errors, events and functions. Removing the five
   therefore moves no later slot, so **no `__gap_draw…` placeholders are needed.**
6. **No test hard-codes a registry slot.** Repo-wide `vm.store`/`vm.load` sweep hits only
   `Cdp` and `Collateral` (`test/Cdp.t.sol:607,612,615`;
   `test/gas-audit/MembraneLiquidateGas.t.sol:225,426`;
   `test/integration/RevenueDistributionIntegration.t.sol:973-990`;
   `test/Vesting.t.sol:701,712`). No `stdstore`/`vm.store` anywhere targets
   `LqProfileRegistry`.

### Design chosen (smallest correct one)

solc 0.8.28's `transient` data location is value-types-only, so the two dynamic arrays get a
**manual transient layout** behind two one-line helpers:

- `_drawAsset` / `_drawPremium` / `_drawOpen` → `transient` state variables (value types).
- `_drawV` / `_drawP` → `uint256 transient _drawVLen` / `_drawPLen` for the length, elements
  at `tstore/tload(_DRAW_V_BASE + i)` / `(_DRAW_P_BASE + i)` with keccak-derived bases.

Semantics preserved exactly:
- `delete _drawV` (len→0, elements unreachable) ≡ `_drawVLen = 0`.
- the `push(0)` ×n loop ≡ set len = n **and** explicitly zero elements `[0..n-1]`, still
  executed **before** the `if (vTotal == 0 || n == 0) return 0;` early exit, so a leg with
  zero depth still leaves a length-n all-zero draw exactly as today.
- indices are provably in range (`_fillLeg` writes `i < n` where `n` is the length it just
  set; `_creditLeg` iterates `n = len`), so dropping solc's array bounds check is not
  observable.

---

## C6 — `LiquidationEngine` config packing

### Cap audit — the decisive fact

The brief allows narrowing **only** where an existing constructor/setter cap already
guarantees the narrower type fits. Measured against the source:

| field | type | constructor guard | setter guard | narrowable? |
|---|---|---|---|---|
| `liqFee` | uint256 | `:607` `if (liqFee_ > MAX_LIQ_FEE_LE) revert LiqFeeAboveCap(...)` | `:817` same check in `_applyConfigChange("le.liq_fee")` | **YES** — `MAX_LIQ_FEE_LE = 5e16` (`:357`) ≪ 2^96 |
| `liqDebtMinimum` | uint256 | `:617` assigns the default, **no check** | `setLiqDebtMinimum` `:712-716` is `onlyOwner` with **no bound at all** | **NO** |
| `residualDustValue` | uint256 | `:616` assigns the default, **no check** | `setResidualDustValue` `:799-803` is `onlyOwner` with **no bound at all** | **NO** |
| `liquidationDelay` | uint256 | `:608` `if (liquidationDelay_ == 0) revert` — **floor only** | `:823` `if (v == 0) revert` — **floor only** | **NO** |

So three of the four proposed pairs are **skipped by rule**: adding a ceiling to
`liqDebtMinimum`, `residualDustValue` or `liquidationDelay` would change which inputs the
admin functions accept, which the hard rule forbids. Only `{feeExtractor, liqFee uint96}`
ships.

### ABI preservation

`liqFee` stops being `public` (the storage var becomes `uint96 internal _liqFee` declared
immediately after `feeExtractor` so the two share one slot) and gains an explicit
`function liqFee() external view returns (uint256)`, i.e. the same name, the same
`uint256` return type and the same `view` mutability the auto-getter had.

No interface pins any of these signatures: `ILiquidationEngine`
(`contracts/interfaces/IPhaseD.sol:237-251`) declares only `liquidate`/`hasArmedTimer`/
`clearRecoveredTimer`; `contracts/lens/*` has zero references to the engine. No
`vm.store`/`vm.load` in `test/` or `script/` targets a `LiquidationEngine` instance, so the
slot shift is safe.

---

## T1 — fee0 gas scenarios (test-only)

`liqFee` has **no plain setter** — it is behind the 14d+2d timelock
(`AccessControl.requestConfigChange` → `executeConfigChange` → `_applyConfigChange`
`LiquidationEngine.sol:814-820`). The fixture constructs the engine at
`test/RealWiringFixture.sol:244` as `new LiquidationEngine(OWNER, GOV, 1e16, 8 hours,
CDT_DENOM)`, and `0` is a legal constructor value (`0 > MAX_LIQ_FEE_LE` is false). So the
fee0 scenarios **re-construct the engine with `liqFee_ = 0`** before the normal
`_wireEngine()` wiring, which is the fixture's own per-scenario pattern. No existing
scenario is touched.

---

## Results

### Gas — `--isolate`, `membrane-isolate-N2.json` vs `…-N1.json` (already net of refunds)

| scenario | N1 | N2 | Δ | % |
|---|---:|---:|---:|---:|
| **S1r registryWired steady (C4 lands here)** | 845,269 | **812,548** | **−32,721** | −3.87% |
| S2 bandBreach steady (headline) | 765,664 | 763,599 | −2,065 | −0.27% |
| S1 timerExpiry steady | 856,366 | 854,283 | −2,083 | −0.24% |
| S2 virgin | 1,086,948 | 1,084,883 | −2,065 | −0.19% |
| S3 3slots virgin | 1,308,078 | 1,306,013 | −2,065 | −0.16% |
| S3b walk30 virgin | 1,100,932 | 1,098,867 | −2,065 | −0.19% |
| S5 smallPosition steady | 734,332 | 732,267 | −2,065 | −0.28% |
| S6 batch N1 / N5 / N20 | 790,176 / 2,396,236 / 8,418,904 | 788,111 / 2,393,911 / 8,415,604 | −2,065 / −2,325 / −3,300 | ≈−0.1% |
| S7b / S7c / S7d oracle shapes | 774,204 / 786,751 / 825,686 | 772,139 / 784,686 / 823,621 | −2,065 ea | ≈−0.26% |
| C0 / C1 controls | 21,191 / 4,057 | unchanged | 0 | 0 |
| **S2 steady fee0** (new) | — | **746,808** | −16,791 vs S2@N2 | |
| **S1r steady fee0** (new) | — | **795,757** | −16,791 vs S1r@N2 | |

C6 is the −2,065 that appears on EVERY scenario (one cold config SLOAD becomes warm).
C4 is S1r-only: −32,721 − (−2,065) = **−30,656**, against the map's −30,000 estimate.
The two fee0 twins price the owner-ruled production shape at a further **−16,791**.

### Sizes

| contract | before | after | Δ | ceiling | ok |
|---|---:|---:|---:|---|---|
| Cdp | 54,518 | 54,518 | 0 | byte-identical | yes (file untouched) |
| LiqQueue | 21,881 | 21,881 | 0 | — | yes |
| LiquidationEngine | 22,201 | **22,251** | +50 | ≤ 22,300 | yes |
| LiquidationEscrow | 3,066 | 3,066 | 0 | — | yes |
| LqProfileRegistry | 20,574 | **20,468** | **−106** | ≤ 20,874 and < 24,576 | yes |
| TranchePotAdapter | 659 | 659 | 0 | — | yes |

### Verification

- **ABI identical** for both edited contracts (order-insensitive `jq` sort + `diff`):
  LiquidationEngine 118 entries, LqProfileRegistry 139 entries. Saved as
  `abi-*-{before,after}.json`.
- **Storage layout**: registry slots 0-32 unchanged, 33-37 (`_drawV`…`_drawOpen`)
  simply gone — they were the LAST five variables, so nothing shifted and no
  placeholder gaps were needed. Engine: `_liqFee` at slot 16 offset 20 beside
  `feeExtractor` (slot 16 offset 0); `liqDebtMinimum` onward shift down one slot, which
  no test depends on.
- **Suites — all UNMODIFIED, 1,305 passed / 8 pre-existing failures / 1 skipped.**
  The 8 are `UsdcBlacklistAuction` `AssetTokenAlreadyWired(USDC)`, exactly the
  pre-existing set N1 documented (18/8, unchanged).
- **Traces**: S2 500/500 lines, S1r 585/585 lines compared with bracketed gas stripped.
  Only differences are the harness's own gas-measurement return, its
  `(balance, gas, 0, refund, balance)` tuple, and (S1r) the registry's deployed-code
  size. **Refund is 93,600 in both N1 and N2.** Every call target, argument, `emit` and
  protocol return value is identical; the engine's new explicit `liqFee()` getter adds
  no call to the path.
- **Both deploy sims print "Script ran successfully"**.

### Environment note (cost the session ~1h)

`solc` was being **OOM-killed** (`Error: solc exited with signal: 9 (SIGKILL)`) because
the Data volume was at **100% (92 MiB free)** on an 8 GB machine — macOS could not grow
swap. 2.27 GB of regenerable caches were freed (GoogleUpdater `crx_cache`,
`Caches/Google`, the Claude-desktop ShipIt update staging dir, pip/typescript/Homebrew
caches, `npm cache clean`) and the build then completed. Builds have since consumed it
back down to ~1.7 GB free — **this will recur.**

## Status

- [x] baseline sizes / ABIs / storage layouts captured
- [x] C4 implemented
- [x] C6 implemented (single `{feeExtractor, _liqFee uint96}` pair; other three skipped)
- [x] T1 implemented
- [x] verification 1-6 — all green
