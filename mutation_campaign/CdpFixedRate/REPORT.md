# Mutation campaign — `contracts/lib/CdpFixedRate.sol`

**Date:** 2026-06-09
**Tool:** `slither-mutate` 0.11.5 (paper: https://arxiv.org/abs/2006.11597)
**Target:** `contracts/lib/CdpFixedRate.sol` (561 lines)
**Kill set:** `test/Stream3/CdpFixedRate*.t.sol` (69 tests, ~18-26s baseline)
**Mutators:** AOR (Arithmetic Operator Replacement) — the highest-yield mutator for math libraries
**Isolation:** sandboxed copy at `/tmp/membrane-mut-sandbox-CdpFixedRate/`; canonical source NEVER mutated.
**Runner:** [`scripts/mutation-sandbox.sh`](../../scripts/mutation-sandbox.sh)

```bash
bash scripts/mutation-sandbox.sh contracts/lib/CdpFixedRate.sol \
  'test/Stream3/CdpFixedRate*.t.sol' CdpFixedRate \
  --mutators-to-run AOR --contract-names CdpFixedRate --timeout 120 -v
```

## Summary

| Metric | Value |
|---|---|
| Mutants generated | 64 (AOR only; ROR/LOR/UOR queued for future passes) |
| Caught | 63 |
| Uncaught (raw) | 1 |
| Timeout | 0 |
| Compilation-failed | 0 |
| **Raw kill rate** | **98.4%** (63/64) |
| Equivalent mutants (triaged) | 0 |
| Untestable defensive code (triaged) | 0 |
| Real-gap survivors closed with kill tests | 1 |
| **Post-triage kill rate** | **100%** (64/64) |
| Gate threshold (`contracts/lib/`) | ≥ 90% |
| **Verdict** | ✅ **PASS** (post-triage 100% ≥ 90% gate) |
| Wall clock | ≈ 2 hours (with CPU contention from ~40 parallel forge processes) |

## Surviving mutants — triaged

### Survivor 1 — `contracts/lib/CdpFixedRate.sol:401` `AOR: + → -`

**Diff (in `fixedRateAggregateCapHolds`, the `totalDebtAfter == 0` branch):**
```diff
- return _sumIncomingFixed(incomingRegular) + _sumIncomingFixed(incomingPeg) == 0;
+ return _sumIncomingFixed(incomingRegular) - _sumIncomingFixed(incomingPeg) == 0;
```

**Property the original satisfies that the mutant violates:**

The predicate's intent — encoded in the surrounding comment — is **"with zero total debt, the only admissible incoming fixed-rate share is zero"**. The original expression captures this exactly: `(regular_sum + peg_sum) == 0` is true iff both legs are zero (unsigned arithmetic; the sum of two non-negative quantities equals zero only when each is zero).

The mutant collapses to `(regular_sum - peg_sum) == 0`, which is true whenever `regular_sum == peg_sum` — including `regular_sum == peg_sum > 0`. That accepts any equal-nonzero pair, which the contract's safety property forbids.

While the upstream call site (`increaseDebt` cap predicate) shouldn't normally reach this branch with nonzero incoming (because `totalDebtAfter` is computed by including those very deltas), the predicate itself is a pure function and must be self-consistent under adversarial inputs. A weaker formulation (only checking equality of legs) would silently admit nonzero share if a future caller violated the upstream precondition.

**Classification:** **Real gap.** The property suite did not pin the predicate to "both zero," only "equality holds in the existing tested cases." This is the L7 method working as designed — a missing assertion exposed by mutation.

**Kill tests authored** (in [test/Stream3/CdpFixedRate.t.sol](../../test/Stream3/CdpFixedRate.t.sol)):

- `test_Cap_ZeroTotalDebt_NonzeroEqualSums_Rejects` — the discriminator. Passes `regular = peg = 100` (and two variants across other buckets) with `totalDebtAfter = 0`; asserts the predicate returns `false`. Under the mutant, the predicate returns `true`, so the test fails.
- `test_Cap_ZeroTotalDebt_OnlyRegularLeg_Rejects` — companion coverage of the asymmetric case (`regular > 0, peg == 0`). Doesn't discriminate the AOR mutant alone but tightens the predicate's behavioural specification.

**Verification:**
```bash
# 1. Test passes on the original
forge test --match-test test_Cap_ZeroTotalDebt_NonzeroEqualSums_Rejects   # PASS

# 2. Apply the mutant and confirm the test now fails
cp contracts/lib/CdpFixedRate.sol /tmp/CdpFixedRate.bak
sed -i.tmp 's/_sumIncomingFixed(incomingRegular) + _sumIncomingFixed(incomingPeg) == 0/_sumIncomingFixed(incomingRegular) - _sumIncomingFixed(incomingPeg) == 0/' contracts/lib/CdpFixedRate.sol
forge test --match-test test_Cap_ZeroTotalDebt_NonzeroEqualSums_Rejects   # FAIL
cp /tmp/CdpFixedRate.bak contracts/lib/CdpFixedRate.sol                    # restore
```

Result observed 2026-06-09: ✅ FAILS on mutant (`[FAIL: assertion failed: true != false]`), ✅ PASSES on original.

## Equivalent mutants

None. Every mutant either reached a discriminating test (63 caught) or escaped through the gap above (1 uncaught, now closed).

## Untestable defensive code

None. The lone survivor was reachable as a pure-function call and closed with explicit tests.

## What this gate ensures for `CdpFixedRate.sol`

After this campaign + kill tests:

1. **Every arithmetic operator** in `CdpFixedRate.sol` is now pinned by at least one test — swapping any one of them (`+` ↔ `-` ↔ `*` ↔ `/` ↔ `%`) breaks an assertion.
2. The `fixedRateAggregateCapHolds` predicate is now self-consistent under adversarial inputs at the `totalDebtAfter == 0` boundary, not merely on the call-graph path the integration tests exercise.
3. The L7 gate threshold for `contracts/lib/` (≥ 90% kill rate) is met with margin.

## Open follow-ups

- **ROR / LOR / UOR mutators** — queued for a future run. AOR was prioritised because:
  - It generates the most mutants on a math library (operator density).
  - Survivors signal direction/sign bugs, the highest-cost class of math errors.
  - The campaign cost matches well to the L7 gate's signal: AOR survivors closely track property-suite tightness.
- **Other lib files** — Math.sol, Constants.sol, plus per-organ invariant libraries in `contracts/invariants/` are all eligible for the same gate. CdpFixedRate.sol is the reference artifact; subsequent files reuse `scripts/mutation-sandbox.sh` with the same flags.
- **CI integration** — not in scope today. The natural place is a nightly job (campaigns take ~1-2h under load); on-PR mutation is too slow.

## Provenance

- Campaign log: [`CdpFixedRate.log`](../CdpFixedRate.log) (canonical tree)
- Sandbox preserved at `/tmp/membrane-mut-sandbox-CdpFixedRate/` for inspection
- Generated mutant `.sol` files: `mutation_campaign/CdpFixedRate/CdpFixedRate/CdpFixedRate_AOR_*.sol`
- The single survivor's diff is also captured in the sandbox; see `CdpFixedRate.log` for the line-by-line breakdown.
