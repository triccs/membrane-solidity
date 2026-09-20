# N1 — pure-mechanics gas batch — SHIPPED: C8 + C10 + C15, −9,853 gas (−1.27%)

Worktree `.claude/worktrees/gas-audit-liquidation`, branch `feat/liquidation-gas-neutral`,
base `02f2907d`. HARD RULE: no functional behaviour change. **NOT committed.**

## Shipped

| item | contracts | result |
|---|---|---|
| **C8** transient reentrancy guards | LiqQueue, LiquidationEngine, LiquidationEscrow | shipped |
| **C10** hoist `q.maxPremium` into `mp` | LiqQueue `liquidate` | shipped |
| **C15** collapse the invariant double-read | LiqQueue `_checkInvariantsForQueue` | shipped |
| C11 `.length` caches | — | **dropped**: Cdp must stay byte-identical |
| C14a/b `_recalledDebtThisLiq` / `coveredAtLastAccrual` | — | **dropped**: Cdp must stay byte-identical |
| C14c `biddingEscrowTotal -= b` | — | **dropped**: +7 B on Escrow, which may not grow |

`contracts/Cdp.sol` is **untouched** (`git status` clean, 54,518 B byte-identical to HEAD).

## Gas — `--isolate`, `gas-audit/results/membrane-isolate-N1.json` vs `…-R1.json`

The `--isolate` snapshot IS the net transaction cost: Foundry runs each top-level
call as its own transaction, so EIP-3529 refunds are already applied. The
`__refund` key is informational; **subtracting it from the snapshot double-counts.**

| scenario | R1 | N1 | Δ | % |
|---|---:|---:|---:|---:|
| **S2 bandBreach steady (headline)** | 775,517 | **765,664** | **−9,853** | −1.27% |
| S1 timerExpiry steady | 866,219 | 856,366 | −9,853 | −1.14% |
| S1r registryWired steady | 855,126 | 845,269 | −9,857 | −1.15% |
| S2 virgin | 1,096,801 | 1,086,948 | −9,853 | −0.90% |
| S3 3slots virgin | 1,318,155 | 1,308,078 | −10,077 | −0.76% |
| S3b walk30 virgin | 1,114,033 | 1,100,932 | **−13,101** | −1.18% |
| S5 smallPosition steady | 744,185 | 734,332 | −9,853 | −1.32% |
| S6 batch N1 | 800,029 | 790,176 | −9,853 | −1.23% |
| S6 batch N5 | 2,421,501 | 2,396,236 | −25,265 | −1.04% |
| S6 batch N20 | 8,501,964 | 8,418,904 | −83,060 | −0.98% |
| S7b / S7c / S7d oracle shapes | 784,057 / 796,604 / 835,539 | 774,204 / 786,751 / 825,686 | −9,853 ea | ≈−1.2% |
| C0 / C1 controls | 21,191 / 4,057 | unchanged | 0 | 0 |

S3b gets −13,101 (vs −9,853) because C10's hoist removes a re-SLOAD from a
30-tier walk; S3 gets −10,077 for the same reason at 3 tiers.

### Correction to the earlier C8 write-up
An earlier pass in this session reported C8 as a **+4,379 net regression**. That was
wrong: it subtracted `__refund` from a snapshot that is already net, double-counting
the refund. The true decomposition for Engine+Escrow alone was
Δgross ≈ −12,421, refund −8,400, Δnet = **−4,021**. Adding LiqQueue's guard brings
the shipped total to −9,853. **GAS_AUDIT §3 row C8 estimated −8,000 net; measured
−9,853 for C8+C10+C15 together, of which C8 is the large majority.**

## Sizes

Ceiling policy: Cdp byte-identical; Engine/Escrow may not grow; LiqQueue may grow
while staying ≥ 2,600 B under EIP-170 (≤ 21,976 B).

| contract | pre-edit | final | Δ | ceiling | ok |
|---|---:|---:|---:|---|---|
| Cdp | 54,518 | 54,518 | 0 | byte-identical | ✅ |
| LiqQueue | 21,815 | **21,881** | +66 | ≤ 21,976 (2,695 B headroom) | ✅ |
| LiquidationEngine | 22,205 | 22,201 | −4 | no growth | ✅ |
| LiquidationEscrow | 3,070 | 3,066 | −4 | no growth | ✅ |

`audit/size-baseline.txt` LiqQueue line updated 21,815 → **21,881**.

**`scripts/check-sizes.sh` is pre-existing-red on this branch** and flags 11
contracts, none of them caused by this batch: Cdp (baseline stale by 6,556 B —
untouched here), LiquidationEngine (stale by 1,079 B — this batch *shrank* it),
plus Collateral, CuratorRegistry, CuratorVault, FrontendLens, LqBidderDeployer,
LqBidderVault, Oracle, PointsSystem, Transmuter — all untouched. Those baselines
need a separate, justified refresh; deliberately not done here.

**Size effects are NON-LINEAR — do not attribute bytes per item.** Measured during
selection: removing C8 from LiqQueue made it *bigger* (21,866 → 22,200). Under
via-IR at `optimizer_runs = 200`, one extra long-lived local in a large function
flips the Yul stack allocator into spilling. Candidates must be measured as a
*configuration*.

## Verification (all on the shipped configuration)

- **Storage layouts IDENTICAL** for all four contracts — label, slot and offset
  equal across 18 / 26 / 4 / 55 variables. (LiqQueue's raw JSON differs only in
  solc-internal AST node ids embedded in type strings, e.g.
  `ConfigChangeRequest)6044_storage` → `…6070_storage`; slots and offsets are
  unchanged.) OZ 5.6.1 `ReentrancyGuard` and `ReentrancyGuardTransient` share the
  same ERC-7201 slot constant `0x9b779b17…5f00` and the same
  `ReentrancyGuardReentrantCall()` selector, so no sibling slot moves and revert
  data is byte-identical.
- **Suites, all UNMODIFIED — 1,071 passed, 8 failed (pre-existing), 1 skipped:**
  LiqQueue 92 · LiquidationEngine 57 · LiquidationQueueWiring 3 ·
  N1CdpThresholdToDelay 3 · Hp50SharedPrincipal 17 · W6Stage3LqVirtualBid 13 ·
  Cdp 127 · LiqQueueInvariants 30 · LqVirtualBidInvariants 8 · CdpInvariants 27 ·
  LqProfile/* 39 · regression/* 37 · Stream4/* 53 · DeploymentVault/* 146 ·
  CS3Containment 23 · CarryCoverage 16 · RevenueDistributor 65 · Transmuter 297.
  Reentrancy-exercising suites all green (`DeploymentVault/Reentrancy.t.sol` 15/0).
- **`UsdcBlacklistAuction.t.sol` 18/8 — PRE-EXISTING.** Verified by re-running the
  suite at HEAD with the change reverted: identical 18/8 and the identical 8 test
  names, all `AssetTokenAlreadyWired(USDC)`. Not caused by this batch.
- **Trace diffs vs R1 clean.** `trace-S2_bandBreach_steady-isolate-N1.txt` and
  `trace-S1r_bandBreach_registryWired_steady-isolate-N1.txt` diffed against their
  `-R1` counterparts with gas figures stripped: across 489 / 576 trace lines the
  ONLY differing lines are the harness's own gas-measurement return, its
  `(balance, gas, 0, refund, balance)` tuple, and the `snapshotValue` refund arg.
  Every call target, function, argument, `emit` and protocol return value is
  identical. Traces also regenerated for S3 and S5 (no `-R1` counterpart on disk,
  so no diff was possible).
- **Both deploy sims print "Script ran successfully"**
  (`DeployLiquidationCore.s.sol`, `DeployFullSystem.s.sol`).

## Why each shipped item is behaviour-preserving

- **C8** — identical guard slot and identical revert selector; only the backing
  store changes (SSTORE→TSTORE). EIP-1153 transient storage is rolled back on
  revert exactly like storage, so try/catch behaviour is unchanged. No contract in
  `contracts/` reads `_reentrancyGuardEntered()` on these three. `prague` is the
  default EVM target, so EIP-1153 is available.
- **C10** — `q.maxPremium` is written only by `addQueue` (`:1129`) and
  `updateQueue` (`:1181`), both `external nonReentrant` on the same contract, so
  neither can run while `liquidate` holds the guard. The value is invariant across
  both walks and every `_rangeMask` argument.
- **C15** — the three global config fields are read once and passed as arguments.
  Reads have no side effects, so hoisting them above the global check cannot
  change behaviour; predicate set, evaluation order and revert selectors are
  unchanged, and the `q.exists` early return still runs after the global check.
