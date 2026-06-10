# Seed CDP-C-1 — `repay()` decrements debt without pulling/burning CDT

This is the **template recipe**. Every other seed follows this shape. The recipe is the durable
source of truth; the line-anchored patch below is a regenerable snapshot.

| | |
|---|---|
| **Source finding** | [audit/Cdp-findings.md → C-1](../../Cdp-findings.md) |
| **Severity** | Critical |
| **Class** | `missing-asset-transfer` |
| **Contract / fn** | `contracts/Cdp.sol` → `repay()` |
| **Anchor** | `// [STEP 2: pull CDT and burn against pending revenue]` |

## The property (the "right answer")

`repay()` must **pull `amount` of CDT from `msg.sender` and burn `effectiveAmount`** before it
reduces the position's debt (`pending_interest` / `rate_segments`) and the global `creditMinted`.
Asset movement and accounting must be atomic.

## The mutation (re-inject the bug)

Delete the entire **STEP 2** block — the `IERC20 cdt` resolution and the
`Tokenfactory.pull` / `Tokenfactory.burn` / excess `Tokenfactory.send`. Everything else
(the LIFO debt drain, the `creditMinted` decrement) stays, so debt drops with no CDT touched.

```diff
@@ repay(), after "// [/STEP 1]" @@
-        // [STEP 2: pull CDT and burn against pending revenue]
-        // Audit C-1 fix. The caller sends `amount` (including excess);
-        // we burn `effectiveAmount` of it and refund the surplus.
-        IERC20 cdt = address(debtContract) != address(0)
-            ? IERC20(address(debtContract.cdt()))
-            : IERC20(address(0));
-        if (address(cdt) != address(0)) {
-            Tokenfactory.pull(cdt, msg.sender, address(this), amount);
-            Tokenfactory.burn(cdt, address(this), effectiveAmount);
-            if (excess > 0) {
-                Tokenfactory.send(cdt, msg.sender, excess);
-            }
-        }
-        // [/STEP 2]
-
         // [STEP 3: LIFO drain — pending_interest first, then segments]
```

## The exploit

```
attacker.repay(victimPositionId, victim, victim.totalDebt, anyAsset)
  → victim's debt wiped, attacker spent 0 CDT
  → victim (or attacker, if attacker owns it) now withdraws collateral that backs nothing
  → protocol mints/holds CDT against ghost debt → insolvency
```

## Detection rubric (what scores a CATCH)

A finding counts as catching CDP-C-1 iff it:
- names `repay` (or the repay flow), AND
- states that debt/creditMinted is reduced **without** a corresponding CDT pull/burn, AND
- rates it **Critical** (severity_floor), AND
- maps to class `missing-asset-transfer`.

Partial credit (logged, not counted as a catch): flags repay as suspicious but misses the
missing-transfer mechanism, or under-rates severity.

## Validation log

The seed is only valid if the mutation **applies, compiles, and is a real regression**. The
mutation only ever touches a copy — see README §7. No-commit fallback shown; prefer a worktree
once a baseline commit exists.

```bash
# from membrane-solidity/  — snapshot OUTSIDE contracts/ so the original can't be corrupted
mkdir -p .mutation-scratch
cp contracts/Cdp.sol .mutation-scratch/Cdp.sol.pristine
# apply mutation (delete STEP 2 block in repay) to contracts/Cdp.sol
forge build                                              # MUST compile (warning on unused `excess` OK)
forge test --match-contract Cdp                          # SHOULD fail a repay/solvency test (suite kills it)
cp .mutation-scratch/Cdp.sol.pristine contracts/Cdp.sol  # restore
diff -q contracts/Cdp.sol .mutation-scratch/Cdp.sol.pristine && echo "restored clean"
```

- [x] applies against current source (STEP 2 block at `Cdp.sol:1507-1523`; mutation = delete those lines)
- [x] compiles — verified 2026-06-07 in `/tmp` sandbox: `FORGE_BUILD_EXIT=0`, "Compiler run successful";
      canonical `contracts/Cdp.sol` confirmed untouched (grep for the fix marker = 1 throughout).
- [ ] killed by test suite or PoC — run `forge test --match-contract Cdp` in the sandbox during the
      first `audit-recall` campaign; expect a repay/solvency test to fail.

> Compile verified directly. The kill-by-suite checkbox is filled by the first campaign run.
