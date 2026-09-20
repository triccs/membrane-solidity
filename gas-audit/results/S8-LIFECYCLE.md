# S8 — Position lifecycle: USER-side gas of an ordinary Cdp join/exit

**Date:** 2026-09-18 · **Branch:** `proposal/liquidation-gas-behavioral` (worktree
`gas-audit-liquidation`) · **Forge:** matches `GAS_AUDIT.md` (solc 0.8.28, via-IR,
`optimizer_runs = 200`, EVM `prague`).

**Purpose:** input to the "lite bucket" pooled-LTV-vault design question — a pooled
vault would open **one** Cdp position per bucket, so every user join/exit is a
marginal mutation of that one shared position (or, in the wrapper shape below, a
call routed through a contract that owns it). This measures what that costs
**today**, against the ordinary per-user-owns-their-own-position baseline.

Harness: `test/gas-audit/MembranePositionLifecycleGas.t.sol`, reusing
`RealWiringFixture` (the same real Cdp/Collateral/Debt deployment
`MembraneLiquidateGas.t.sol` uses) but wiring **no** LiquidationEngine/LiqQueue/
LiqEscrow beyond what `Cdp.initialize` requires — none of `deposit` / `withdraw` /
`increaseDebt` / `repay` / `closePosition` touch the liquidation path. Single
collateral (WETH-like, fixed $2000 price, never moved), no venues.

All numbers are `--isolate` (net of EIP-3529 refunds, including the 21,000
intrinsic + calldata — same convention as `GAS_AUDIT.md`). Refund shown
separately for reference; it is already subtracted from the headline gas figure.

Run:
```
ATTR_SUFFIX=-isolate-S8 forge test \
  --match-path test/gas-audit/MembranePositionLifecycleGas.t.sol \
  --skip CuratorAprRate.t.sol --isolate -vv
```
9/9 tests pass (7 required S8 scenarios + 2 auxiliary comparison controls, see §3).
Raw snapshot: `gas-audit/results/membrane-isolate-S8-lifecycle.json`.

---

## 1. Headline table

ETH price fixed at **$3,600**. Two fee levels: **1.5 gwei** (typical L1 quiet
period) and **50 gwei** (busy).

| Scenario | Call sequence | Gas (isolate) | Refund | ETH @ 1.5 gwei | USD | ETH @ 50 gwei | USD |
|---|---|---:|---:|---:|---:|---:|---:|
| `S8_deposit_existingPosition` | `Cdp.deposit(pid, owner, [WETH: 1e18])` | **190,817** | 2,800 | 0.000286 | $1.03 | 0.009541 | $34.35 |
| `S8_openPosition_depositOnly` | `Cdp.deposit(0, owner, [WETH: 10e18])` | **459,949** | 2,800 | 0.000690 | $2.48 | 0.022997 | $82.79 |
| `S8_borrow_existingPosition` | `Cdp.increaseDebt(pid, WETH, 100e18)` | **356,913** | 2,800 | 0.000535 | $1.93 | 0.017846 | $64.24 |
| `S8_open_deposit_borrow_oneTx` | `CdpRouter.depositAndBorrow(0, [WETH:10e18], WETH, 5000e18, [])` | **733,966** | 48,200 | 0.001101 | $3.96 | 0.036698 | $132.11 |
| `S8_repay_partial` | `Cdp.repay(pid, owner, 50e18, WETH)` | **343,734** | 65,300 | 0.000516 | $1.86 | 0.017187 | $61.87 |
| `S8_repay_full_withdraw_all` | `Cdp.closePosition(pid, 1e18, WETH)` | **392,841** | 98,210 | 0.000589 | $2.12 | 0.019642 | $70.71 |
| `S8_wrapper_open_borrow` | `LiteBucketWrapper.joinAndBorrow(1e18, 100e18)` | **487,399** | 45,400 | 0.000731 | $2.63 | 0.024370 | $87.73 |

## 2. Auxiliary comparisons (not among the 7 required keys, kept for the design read)

| Scenario | Call sequence | Gas (isolate) | Refund |
|---|---|---:|---:|
| `S8_open_deposit_borrow_twoCalls_deposit` + `_borrow` | `Cdp.deposit(0,...)` then `Cdp.increaseDebt(...)`, 2 separate txs | 459,949 + 329,705 = **789,654** | 2,800 + 2,800 |
| `S8_router_join_existingPosition_control` | `CdpRouter.depositAndBorrow(pid, [WETH:1e18], WETH, 100e18, [])` on the SAME existing position/increment as the wrapper row above | **481,542** | 48,200 |
| direct 2-call equivalent of the wrapper join | `S8_deposit_existingPosition` (190,817) + `S8_borrow_existingPosition` (356,913) | **547,730** | 2,800 + 2,800 |

---

## 3. What each number means for the design

**One tx beats two, by more than routing/wrapper overhead costs.** `S8_open_deposit_borrow_oneTx` (733,966, via `CdpRouter`) is **55,688 gas cheaper** than the raw two-call sum (789,654) — not because the router is efficient, but because `--isolate` charges the 21,000 intrinsic + calldata **once** instead of twice. Same pattern for the wrapper: `S8_wrapper_open_borrow` (487,399, one tx) is 60,331 gas cheaper than the direct two-call sum (547,730, two txs). **Do not read either "cheaper than direct" result as the indirection being free** — it isn't; see the next point.

**The wrapper's true indirection cost, isolated from the one-tx-vs-two-tx effect, is small: ~5,857 gas (~1.2%).** `S8_router_join_existingPosition_control` (481,542) measures the SAME actor, SAME existing position, SAME 1 WETH / 100 CDT increment, in ONE tx, but via `CdpRouter` — which routes the position to the **user's own** ownership (no forwarding transfer needed, since `Cdp.increaseDebt` mints CDT straight to `p.owner` = the user). `S8_wrapper_open_borrow` (487,399) does the identical increment through a wrapper that **owns the bucket position**, so it must forward the minted CDT back out with one extra ERC20 `transfer`. The 5,857 gas delta is that one transfer plus the wrapper's own external-call frame overhead — i.e., **the pooled-bucket shape itself is cheap**; a real design's added cost will come from share-accounting (mint/burn/exchange-rate bookkeeping) layered on top of this floor, not from the join/exit indirection.

**Cdp has no native multicall.** Confirmed by grep (`function multicall`, `openPosition` — no matches in `contracts/Cdp.sol`); `deposit` / `withdraw` / `increaseDebt` (×2 overloads) / `repay` / `closePosition` are the only user-facing mutators. The only shipped one-tx bundling is the periphery `contracts/periphery/CdpRouter.sol` (`depositAndBorrow` / `repayAndWithdraw`), which requires one-time unmeasured `setPositionOperator` consent. `closePosition(pid, 1e18, borrowAsset)`, however, **is already a native one-tx full repay+withdraw** — no router needed for exit (`S8_repay_full_withdraw_all`).

**Opening a brand-new position (`S8_openPosition_depositOnly`, 459,949) costs 2.4x an incremental deposit onto an existing one (`S8_deposit_existingPosition`, 190,817)** — the gap is the position struct's first-touch storage (new id, `userPositionIds` push, `CAsset` array creation) that priming cannot and should not hide (mirrors `MembraneLiquidateGas.t.sol`'s own treatment of position-level cold reads).

## 4. Traps hit while building this harness

- **Daily borrow-quota, not debtMinimum.** The instructed trap to watch for was `debtMinimum` — `RealWiringFixture` sets it to 1 wei-of-CDT (`test/RealWiringFixture.sol:222`), so it never binds here. The REAL trap was `Debt.mintBorrow`'s daily quota (`contracts/Debt.sol:339-366`, `_windowQuota` at `:597-612`): quota = 10% of `cdt_minted` **as of the current day-window's start**, with a genesis carve-out (quota = `debt_cap`, effectively unbounded) only while that window opened at exactly zero. A stray `skip(1 days)` placed before a scenario's first borrow (in `test_S8_open_deposit_borrow_oneTx`/`_twoCalls`) rolled the window after `_primeLifecycle()`'s small background debt (800 CDT) was already on the books, collapsing the quota to 80 CDT — well under the 5,000 CDT open-borrow, and the run failed `DailyQuotaExceeded(5000e18, 80e18)`. Fix: never `skip()` between priming and a scenario's first borrow in the same test; every scenario here either borrows inside the genesis-carve-out window `_primeLifecycle()` opens, or borrows a small increment against an already-large `cdt_minted` established earlier in the same test. **This is a real constraint on the pooled-bucket design**, not a test artifact: bootstrapping a large bucket balance in a single day is throttled to 10% of the system's existing total debt.
- **Steady-state priming needed a different shape than the liquidation harness's `_prime()`.** The liquidation suite's primer fully drains its throwaway position (debt → 0) because it's warming LiqQueue/engine singleton slots that persist non-zero once touched. Here, a full repay would zero `totalBorrowedAgainstAsset[WETH]` / `collateralRateAssurance[WETH]` / the WETH supply-cap `current` slot right back out, making the measured scenario's own first write to each shared aggregate a virgin-costing zero→nonzero SSTORE again. `_primeLifecycle()` instead repays only PART of the primer's debt (200 of 1,000 CDT), leaving 800 CDT / 5 WETH permanently outstanding in the background — closer to what "steady state" should mean for a live market (there's always other debt outstanding), and it happens to be exactly what avoids re-triggering the quota's genesis carve-out check unpredictably.
- **`collateral.discoOracle` did NOT need the liquidation harness's slot-write rewiring.** None of `deposit`/`withdraw`/`increaseDebt`/`repay`/`closePosition` cross-call `LtvDisco` when `Collateral.discoOracle == address(0)` (`Collateral.sol:382-384` short-circuits to the flat `temp_ltv` fallback) — confirmed by reading the call path, not assumed. Left at the fixture's default; wiring a real Disco would have added an unpriced cross-call this suite has no reason to charge for.
- **No accrual-realism skip needed on brand-new-position open+borrow scenarios.** A `skip()` before a position exists accrues nothing (the position's `lastAccrued` is stamped at `deposit()` time), so it was pure downside (see the quota trap above) with zero accrual benefit — removed.

## 5. Files

- `test/gas-audit/MembranePositionLifecycleGas.t.sol` — the harness (9 test functions: 7 required S8 scenarios + `test_S8_open_deposit_borrow_twoCalls` and `test_S8_router_join_existingPosition_control` as auxiliary comparisons).
- `gas-audit/results/membrane-isolate-S8-lifecycle.json` — raw `snapshots/membrane.json` S8_* keys from the isolate run.
