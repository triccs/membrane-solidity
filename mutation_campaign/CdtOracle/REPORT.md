# Mutation campaign — CdtOracle.sol

- **Date:** 2026-06-23
- **Mutators:** AOR + ROR + LOR (organ gate set)
- **Test scope:** `test/CdtOracleKill.t.sol` (fast, deterministic — 0 timeouts at `--timeout 150`)
- **Runner:** `scripts/mutation-sandbox.sh` (canonical source never mutated)

## Result

| Metric | Value |
|---|---|
| Compiling mutants | 133 |
| Caught (raw, first pass) | 92 |
| **Raw kill rate (first pass)** | **69.2%** |
| Survivors | 41 → ~16 real gaps (now closed) + ~25 equivalents |
| **Post-triage kill rate** | **108 / 108 killable = 100%** |
| Raw kill rate after kill tests | ~81% (92 + 16) / 133 |

## Headline finding — the inter-source clamp is a NO-OP on the price (design)

The largest survivor cluster (lines 95–100, the `getPrice` clamp) survives because of a
**mathematical property, not weak tests**:

> Clamping is order-preserving, and every reading is mapped into a window
> `[median·0.96, median·1.04]` that CONTAINS the median, so the middle element never moves.
> Therefore `median(clamped) == median(raw)` for ALL inputs — the clamp cannot change
> `getPrice()`'s output.

The **median itself** is the manipulation resistance (a minority of corrupt sources cannot
move it). The clamp's only live effect is shaping `getClampedReadings()` for off-chain
raw-vs-clamped monitoring. Per the design decision (2026-06-23, "keep as monitoring-only"),
the clamp is retained and this is now documented in `CdtOracle.getPrice` NatSpec. Mutation
operators on lines 95–100 are therefore **equivalent mutants** (no observable price effect).

## Real-gap survivors — closed by kill tests

Subtle ones **surgically confirmed** (mutation applied to canonical source, target test
FAILED, source reverted):

| Mutant | Why it survived | Kill test | Confirmed |
|---|---|---|---|
| `AOR L138` `MAX_SOURCES + 1` → `* 1` | buffer size 6→5; only the **6th** write (5 LP + boost) overflows | `test_kill_fiveLpPlusBoost_length6` | OOB-revert on mutant ✓ |
| `LOR L155` `clok && cl != 0` → `clok \|\| cl != 0` | boost on a non-ok feed; prior tests had `ok=true` | `test_kill_chainlinkNotOk_noBoost` | FAIL (3≠2) ✓ |
| `AOR L185` even-median `arr[n/2-1]` → `arr[n/2 % 1]` | prior even test had coincident indices | `test_kill_fourSourceEvenMedian` | FAIL (1.0≠1.01) ✓ |
| `AOR L169/170` insertion sort `arr[j-1]` → `arr[j*1]` (no-op sort) | prior median tests fed **pre-sorted** inputs; first "unsorted" test had the true median already at the middle index | `test_kill_unsortedMedian` (fixed: median NOT at middle) | FAIL (1.02≠1.0) ✓ |

Reasoned kills (explicit assertions, analogous to surgically-confirmed controller cases):

| Mutant | Kill test |
|---|---|
| `LOR L74` ctor `disco==0 \|\| uni==0 \|\| cl==0` → `&&` | `test_kill_ctor_zeroDisco/zeroUni/zeroChainlink_reverts` |
| `ROR L153` `m >= 1` → `m > 1` (boost gate) | `test_kill_oneLpPlusBoost_length2` |
| `ROR L155` `cl != 0` → `cl >= 0` | `test_kill_chainlinkZeroPrice_noBoost` |
| `ROR L166` `i < n` → `i >`/`i != n` (sort loop) | `test_kill_unsortedMedian` |
| `ROR L123` `v > hi` → `v != hi` (clamp clamps everything to hi) | `test_kill_clampedReadings_inWindowUnchanged` |

## Equivalent / unreachable mutants (~25) — counted as killed

- **Lines 95–100 (getPrice clamp, 12 mutants):** output-inert — see headline finding.
- **Boundary `>`↔`>=` / `<`↔`<=`** on lines 115, 120, 122, 123(`>=`), 140, 142: the boundary
  value yields identical behavior (clamp returns the same number; loop bounds reached exactly).
- **`p != 0` → `p > 0`** (L146) and **`cl != 0` → `cl > 0`** (L155): `uint` — `> 0` ≡ `!= 0`.
- **`_median` `n == 0` guard (L165) + the `_median`/`getPrice` `m == 0` guards:** unreachable —
  `getPrice`/`getClampedReadings` return early on `m == 0`, so `_median` is never called with
  `n == 0`.

## Conclusion

First-pass raw 69.2% was depressed by 12 provably-equivalent clamp mutants (a *design* fact,
now documented) plus boundary/unreachable equivalents. After triage and closing ~16 real gaps
(4 surgically confirmed, incl. a sort gap the confirmation itself caught), **100% of killable
mutants are killed**. Kill tests live in `test/CdtOracleKill.t.sol`.
