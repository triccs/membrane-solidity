# N3 — last behaviour-neutral batch — SHIPPED: N3a + half of N3b, −4,313 gas (−0.56%)

Worktree `.claude/worktrees/gas-audit-liquidation`, branch `feat/liquidation-gas-neutral`,
base `b7bac6fd` (N1+N2 committed). HARD RULE: no functional behaviour change.
**NOT committed.**

## Verdicts

| item | verdict |
|---|---|
| **N3a** `Debt` invariant-config packing (C3, Debt half) | **IMPLEMENTED** — 2 cold SLOADs removed |
| **N3b-i** `LiquidationEscrow` `collateralHeld` read-after-write | **IMPLEMENTED** — escrow *shrank* 9 B |
| **N3b-ii** C14c `biddingEscrowTotal -= 0` no-op write | **REJECTED** — +11 B on an escrow that may not grow |
| **N3c** `LiqQueue` (C3, LiqQueue half + leftovers) | **REJECTED** — ≤ ~700 gas available against 95 B of headroom |

---

## N3a — `contracts/Debt.sol`: pack the `_checkInvariants()` config snapshot

### What the map said
`_checkInvariants()` (`Debt.sol:452-482` pre-edit) snapshots 8 cold config slots —
17,100 gas, 57 % of Debt's storage gas — on every Debt entrypoint, and the
liquidation enters Debt 5×.

### Cap audit (the narrowing rule)
Only two of the eight fields have a **pre-existing** ceiling, so only two are
narrowable. Everything else is skipped by rule.

| field | ceiling today | narrowable? |
|---|---|---|
| `basket.base_interest_rate` | `MAX_INTEREST_RATE_BPS = 1e18` (`lib/Constants.sol:60`), checked in the constructor (`Debt.sol:173`) **and** `_applyConfigChange` (`:420`) | **YES** — 1e18 < 2^64 |
| `borrow_limit_pct` | `MAX_DAILY_BORROW_PCT = 1e17` (`lib/Constants.sol:76`), checked in the constructor (`:170`) **and** `_applyConfigChange` (`:426`) | **YES** — 1e17 < 2^64 |
| `basket.debt_cap` | `_applyConfigChange` only enforces a **floor** (`newCap < cdt_minted`, `:416`); constructor has no check | **NO** |
| `borrowWindow.minted_at_window_start` / `.minted_in_window` | no cap anywhere | **NO** |
| `borrowWindow.window_start` | assigned from `block.timestamp`; no cap | **NO** (would be a new bound) |
| `owner`, `governance` | live in `MembraneAccessControl` slots 0/1 — packing them is a base-contract change that moves EVERY organ's layout | **out of scope** |

### Design

`Basket` is **untouched**: it is the constructor's argument type
(`constructor(..., Basket memory initial, uint256 limitPct)`) and 26 call sites
build it with named fields, so narrowing it there would change the constructor
ABI *and* the accepted input range (a >1e18 rate must still reach the existing
`InterestRateAboveCap` revert, not an ABI-decode failure or a silent truncation).

Storage instead moves to a separate packed image:

```
BasketStore internal _basket;   // slot 4..7
  4: cdt_minted            5: pending_revenue       6: debt_cap
  7: base_interest_rate u64 @0 | last_accrued u64 @8 |
     borrow_limit_pct u64 @16 | circuit_breaker @24 | distribute_revenue @25
```

`basket()` and `borrow_limit_pct()` become hand-written getters with exactly the
signatures the auto-getters had (same names, types, order, `view`). Both `uint64`
casts happen **after** the existing cap check, which still decodes a full
`uint256` — so no admin input range moves and no revert changes.

### Effect
Old slots 7 (`base_interest_rate`), 8 (`last_accrued`+flags) and 12
(`borrow_limit_pct`) collapse to one slot 7. Debt's path drops from 11 to 9
distinct slots → **2 cold SLOADs (−4,200)** per liquidation.

### Rejected sub-option — passing already-loaded values into `_checkInvariants()`
`decreaseOutstanding` (`:358-363`) already holds `basket.cdt_minted`, but the map
prices `cdt_minted` at 1 cold + **3 warm** reads across the whole liquidation
(5,300 gas total). Threading it through the 6 `_checkInvariants()` call sites buys
at most ~300 gas and adds a parameter to every one of them. Not taken. The
expensive reads are the **cold** ones, and only packing removes those.

---

## N3b — `contracts/LiquidationEscrow.sol`

### Implemented: the `collateralHeld` read-after-write (§4 of the slot map)
`_assertCollateralBacked(IERC20 token)` re-loaded `collateralHeld[token]` one line
after `move` had written it and while the value was still in scope
(`:274` → `:161`, and `:264` → `:161`). It now takes the value:
`_assertCollateralBacked(IERC20 token, uint256 held)`.

Neutral because `move` is `nonReentrant` and is the **only** writer of
`collateralHeld` in the contract, so nothing — not even the `token.send` that sits
between the write and the assert on `OP_PAY_COLLATERAL` — can change the slot in
between. Same comparison, same operands, same revert.

Measured: **LiquidationEscrow 3,066 → 3,057 B (−9)**.

### Rejected: C14c, `biddingEscrowTotal -= b` when `b == 0`
Worth ~200 gas (one no-op dirty SSTORE plus the warm SLOAD feeding it;
`_assertCdtBacked()` reads the slot on every branch anyway, so the cold read is
not saved). **Measured as a configuration it costs +11 B**: escrow lands at
3,068 B with it and 3,057 B without, against a ceiling of 3,066 B (no growth).
This is the same verdict N1 reached (+7 B there); the number moved because the
surrounding code changed, exactly as the non-linearity warning predicts. Dropped.

---

## N3c — `contracts/LiqQueue.sol`: REJECTED

LiqQueue has **95 B** of headroom (21,881 now, ceiling 21,976). Every candidate
either does not exist or does not clear the >1,000 gas bar:

- `collateralToken[asset]` (`:1408`) and `config.positionsContract` (`:1391`) are
  **single reads** on the path. There is no re-read to remove. Confirmed against
  the map (1 cold, 0 warm each).
- `queues[asset].exists` / `.bidThreshold` / `.maxPremium` are re-derived inside
  `_checkInvariantsForQueue` (`:2483`, `:2490`, `:2486`) after `liquidate`
  already read them — **3 warm SLOADs, 300 gas**, and each needs a new parameter
  threaded through.
- `lqRegistry` is read in `liquidate`'s own frame at `:1463`, `:1465`, `:1468`,
  `:1549` — a local cache removes **~300 gas**; the `:1051` read is inside the
  registry's re-entrant `drawForLeg` callback and cannot be served by a
  `liquidate()`-scoped local at all.
- `lqTransmuter`: the only same-frame site is `:1468`; the other (`:1052`) is in
  that same re-entrant callback. **Nothing to dedupe.**
- `config.maximumWaitingBids` re-reads were **already collapsed by N1's C15**.
- `activeTierMask` / `waitingTierMask` are genuinely **read-modify-write** across
  the tier walk (`:2278`, `:2314`, `:2317`), not redundant reads. A correct fix
  is a read-once/mirror/flush-once rewrite — not behaviour-neutral by inspection,
  and far beyond a local cache.
- Packing: `queues`' `Queue` struct has no field with a pre-existing ceiling, and
  `config` is a **public** struct, so packing it needs an explicit 6-output
  `config()` getter — on a contract with 95 B to spend. Rejected by rule and by
  size.

Ceiling for the whole item was ~700 gas (0.09 %) for several parameter-threading
edits on the tightest contract in the system. **Not worth it.**

---

## Results

### Gas — `--isolate`, `membrane-isolate-N3.json` vs `…-N2.json`
The `--isolate` snapshot is already net of EIP-3529 refunds; `__refund` is
informational and **unchanged on every scenario**.

| scenario | N2 | N3 | Δ | % |
|---|---:|---:|---:|---:|
| **S2 bandBreach steady (headline)** | 763,599 | **759,286** | **−4,313** | −0.56% |
| S2 steady fee0 | 746,808 | 742,495 | −4,313 | −0.58% |
| S1 timerExpiry steady | 854,283 | 849,970 | −4,313 | −0.50% |
| S1r registryWired steady | 812,548 | 808,235 | −4,313 | −0.53% |
| S1r steady fee0 | 795,757 | 791,444 | −4,313 | −0.54% |
| S2 virgin | 1,084,883 | 1,080,570 | −4,313 | −0.40% |
| S3 3slots virgin | 1,306,013 | 1,301,545 | −4,468 | −0.34% |
| S3b walk30 virgin | 1,098,867 | 1,094,554 | −4,313 | −0.39% |
| S5 smallPosition steady | 732,267 | 727,954 | −4,313 | −0.59% |
| S6 batch N1 / N5 / N20 | 788,111 / 2,393,911 / 8,415,604 | 783,798 / 2,388,346 / 8,405,344 | −4,313 / −5,565 / −10,260 | |
| S7b / S7c / S7d oracle shapes | 772,139 / 784,686 / 823,621 | 767,826 / 780,373 / 819,308 | −4,313 ea | ≈−0.55% |
| C0 / C1 controls | 21,191 / 4,057 | 21,191 / 4,057 | **0** | 0 |

−4,313 = the 2 cold Debt SLOADs (−4,200) + the escrow re-read and the warm-read
knock-on. The batch scenarios gain more because Debt is re-entered per position.

### Sizes — real `forge build --sizes --skip CuratorAprRate.t.sol`

| contract | before (N2) | after (N3) | Δ | ceiling | ok |
|---|---:|---:|---:|---|---|
| Debt | 7,076 | **7,199** | **+123** | ≤ +200 B | yes |
| LiquidationEscrow | 3,066 | **3,057** | **−9** | no growth | yes |
| LiqQueue | 21,881 | 21,881 | 0 | ≤ 21,976 | yes |
| LiquidationEngine | 22,251 | 22,251 | 0 | — | yes |
| Cdp | 54,518 | 54,518 | 0 | byte-identical (file untouched) | yes |
| LqProfileRegistry | 20,468 | 20,468 | 0 | — | yes |

`audit/size-baseline.txt` Debt line updated 7076 → **7199** (same treatment N1
gave LiqQueue). Escrow's 3070 ceiling is left alone — it shrank, which the gate
allows.

### Verification

- **ABIs set-identical** (sorted `jq` + `diff`): Debt 84 entries, LiquidationEscrow
  36, LiqQueue 132. `abi-<C>-{before,after}-N3.json` in `gas-audit/results/`.
  The hand-written `basket()` reproduces the auto-getter's output *names* too
  (`cdt_minted, pending_revenue, debt_cap, base_interest_rate, last_accrued,
  circuit_breaker, distribute_revenue`), which `Cdp.sol:4658-4667` destructures.
- **Storage layout** (`layouts/<C>-{before,after}-N3.json`):
  - `LiquidationEscrow` — **identical**.
  - `Debt` — `basket`(4-8)+`borrow_limit_pct`(12) → `_basket`(4-7);
    `borrowWindow` 9→8, `revenueDistributor` 13→11, `auctionContract` 14→12.
    Slots 0-3 (`owner`, `governance`, `pendingOwner`/`_initialized`,
    `pendingChanges`) unmoved. **No test or script hard-codes a Debt slot** —
    the repo-wide `vm.store`/`vm.load`/`stdstore` sweep hits only Cdp, Collateral,
    Vesting, Transmuter, CuratorRegistry and the engine's fee slot. No contract
    inherits Debt or mirrors its layout.
- **Suites, all UNMODIFIED** — full run, `forge test --skip CuratorAprRate.t.sol`:
  **4,173 passed / 9 failed / 3 skipped.** All 9 failures are PRE-EXISTING:
  - 8 × `UsdcBlacklistAuction` `AssetTokenAlreadyWired(USDC)` — the set N1 and N2
    both documented (18/8).
  - 1 × `CoverageContainmentInvariants::test_handlerReachesRealCoverage_andIsBlockedOnTheDV`
    (`an eligible registration must land: 0 != 1`). **Verified pre-existing by
    reverting both files to `b7bac6fd` and re-running that suite: identical
    5 passed / 1 failed, identical message.** N1/N2 never ran this suite (their
    runs were 1,071 / 1,305 tests against a selected set).
  - Named suites all green: Debt 45 · DebtInvariants 14 · RevenueFlow 5 ·
    RealRevenuePathWiring 12 · RevenueDistributionIntegration 7 · Cdp 127 ·
    CdpInvariants 27 · LiqQueue 92 · LiqQueueInvariants 30 ·
    LiquidationEngine 57 · LiquidationQueueWiring 3 · N1CdpThresholdToDelay 3 ·
    regression/* · Stream4/* · gas-audit 30.
- **Trace diffs vs N2 clean.** `S2` 507 lines and `S1r` 592 lines, compared with
  bracketed gas stripped. The ONLY differing lines are the escrow's deployed code
  size (3066 → 3057), the harness's own gas-measurement return, its
  `(balance, gas, 0, refund, balance)` tuple — **refund 93,600 in both N2 and
  N3** — and wall-clock timings. Every call target, function, argument, `emit`
  and protocol return value is identical.
- **Both deploy sims print "Script ran successfully"**
  (`DeployLiquidationCore.s.sol`, `DeployFullSystem.s.sol`).

## Why each shipped item is behaviour-preserving

- **N3a** — values, order and every predicate are unchanged; only the storage
  *image* is narrower. Both narrowed fields are already capped below 2^64 by a
  check that still runs on a full `uint256` before the cast, in both the
  constructor and the timelocked config path, so every accepted/rejected admin
  input and every revert selector is unchanged. The external surface is
  byte-for-byte the same ABI. Reads widen implicitly back to `uint256` where the
  invariant structs expect it.
- **N3b-i** — `move` is `nonReentrant` and is the sole writer of `collateralHeld`,
  so the re-loaded value was provably equal to the one already in scope. Same
  predicate, same operands, same `CollateralLedgerMismatch` revert, same
  emission order.
