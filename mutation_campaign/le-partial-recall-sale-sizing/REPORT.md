# LE partial recall → sale sizing (board R19) — regression and class detector

2026-10-05. Board R19 (filed 2026-10-04 as "LE DEFECT", Low, confirmed by a
static read). Branch `fix/le-partial-recall-sale-sizing`. **Fix PROPOSED, not
merged:** it changes behaviour, so the owner (EBmic) must sign off.

## Defect

`LiquidationEngine._step1_debtAccrue` binds `p.totalDebt` once. Step 1.5
(`_step1_5_venueRecall`) retires `r` of that debt through
`Cdp.applyVenueRecall` and adds it to `p.totalRepaid`. Step 2 re-reads the
POST-recall LTV `L1` from `positionCollateral`. The main lane then sized the
target with `_getRepayQuantities(p)`, whose `loanValue` read the PRE-recall
`p.totalDebt`:

    repayTarget = f(L1) · D0          f(L) = (L − B) / (L · (1 − B))
    sale        = repayTarget − r     (Steps 3-5 sell up to repayTarget − totalRepaid)

The restore-to-B sale for the position the cascade faces is `f(L1) · (D0 − r)`.
The old sale was short by exactly `r · (1 − f(L1))`. When
`f(L1) · D0 ≤ r` (possible only when L0 ≥ 100%), the main lane sold nothing,
but the keeper was still billed on `f(L1) · D0`.

`Cdp.liquidate` STEP 6 only requires the LTV not to increase against the
pre-call snapshot, so every short sale passed.

## Fix (proposed)

`contracts/LiquidationEngine.sol`, `_step2_collateralAssess`, main lane:

    (, uint256 tgt) = _getRepayQuantities(p, p.totalDebt - p.totalRepaid);
    if (tgt > 0) p.repayTarget = p.totalRepaid + tgt;

`_getRepayQuantities` now takes the debt explicitly. The recall-only lane
(STEP 2.5) passes the PRE-recall `p.totalDebt`, because it resets
`currentLtv` to the pre-recall LTV first. Its behaviour is unchanged. When there
is no recall (`totalRepaid == 0`), the main lane computes the old expression.

## Three artifacts (change-control N1)

- **Instance regressions:** `test/regression/LePartialRecallSaleSizing.t.sol`
  - `test_PartialRecall_ThenSale_RestoresToBorrowLtv` — worked example 1
    (L0 90%, r ≈ 5/90 of debt, line 80%, B 77%).
  - `test_PartialRecall_ThenSale_DoesNotLeavePositionAboveLine` — worked
    example 2 (L0 99%, L1 81%).
  - `test_LargeRecall_PreRecallInsolvent_StillSellsToBorrowLtv` — L0 103.4%,
    L1 81%: pre-fix the main lane sold nothing.

  The tests use a REAL `Cdp`, `LiquidationEngine`, `LiqQueue`,
  `LiquidationEscrow` and the CuratorVault→DeploymentVault recall chain.
  The calls go through `Cdp.liquidate`. The only doubles are external: the
  price feed, the external 4626 and the CV's draw-tracker Transmuter. The
  fixture is copied from `StableRecallCureKeeperPaid.t.sol`.
- **Class detector:** `testFuzz_PartialRecall_SaleLandsAtBorrowLtv`. For any
  price shock (L0 80%–110%) and any stake that leaves the position in the
  main lane, it checks two things:
  - the sale is `f(L1) · (D0 − r)`
  - the sale-only landing (fees added back) is B ± 1e-4, two-sided.

  The class is "a Step-2+ sizing term read from a snapshot that Step 1.5
  already changed". A stale debt, LTV or collateral term breaks the identity.
- **Wiring:** an ordinary Foundry test under `test/`. `forge test` and CI
  `foundry.yml` discover it.

## Negative controls (pre-fix RED, pasted)

Pre-fix tree = master `32056e97` + the new test file only:

    [FAIL: sale sized on post-recall debt (D0 - r): 2704886724069572880600 !~= 2956060869565217344785 (... real delta: 8.4969%)] test_PartialRecall_ThenSale_RestoresToBorrowLtv()
    [FAIL: sale sized on post-recall debt: 251055861089515218450 !~= 1343480434782608666279 (... real delta: 81.3130%)] test_PartialRecall_ThenSale_DoesNotLeavePositionAboveLine()
    [FAIL: the main lane must still sell: 0 <= 0] test_LargeRecall_PreRecallInsolvent_StillSellsToBorrowLtv()
    [FAIL: sale == restore-to-B on live debt: 377050993017024555726 !~= 1398623452862638421676 (... real delta: 73.0413%)] testFuzz_PartialRecall_SaleLandsAtBorrowLtv

The measured pre-fix sale in example 1 (2,704.9) matches the board's
analytic 2,705. The restore-to-B sale is 2,956.1.

## Targeted mutants against the fix (detector must kill)

| ID | Mutation | Direction | Result |
|---|---|---|---|
| M0 | the original code (stale debt, no add-back) | under-sale (borrower) | KILLED 4/4 (RED run above) |
| M1 | `repayTarget = tgt` (drop the `totalRepaid +` add-back) | under-sale (borrower) | KILLED 4/4. Example 2 sale 0 vs 1,343. Example 3 sale 0. |
| M2 | size on `p.totalDebt`, keep the add-back | OVER-sale (keeper) | KILLED 4/4. The fuzz found a fresh counterexample (sale 4,596 vs 4,271) after `cache/fuzz` was cleared. |

M1 and M2 move the sale in opposite directions, and the same detector kills
both. So the bound is two-sided (N10). This is a targeted negative control,
not a slither-mutate campaign.

## Post-fix validation

- Full suite: `forge test --skip CuratorAprRate` → 185 suites, **4687 passed,
  0 failed, 4 skipped**. The run includes this file (fuzz 257 runs),
  `StableRecallCureKeeperPaid` 2/2, `Stream4/PartialLiquidation` 11/11 and
  every `Stream4/VenueRecall*` suite.
- `--skip CuratorAprRate`: `test/CuratorAprRate.t.sol` does not compile on
  master `32056e97`. Its errors are a 3-argument `CuratorRegistry.initialize`
  and a removed `setAum`. It is the intentionally-red CS-3 v2 target file
  (`d76438a0`). Because of this, a plain `forge test` on master fails at
  compile time.
- Deploy-conformance sims (the CI `foundry.yml` commands, `--sender
  0x1804…1f38`): `DeployLiquidationCore` and `DeployFullSystem` both end in
  "Script ran successfully".
- Two pre-existing gate failures on master `32056e97` are NOT from this
  change. Neither touches `LiquidationEngine`:
  - `check-selector-conformance.py`: no artifact for `VenueVaultFactory`.
    The map entry came in with `e8e80eb8`, and no contract has that name.
  - `check-unguarded-mutators.py`: `Collateral.pokeLtv(bytes32)` is
    unclassified (`5c80f1bc`).
- Not run: `scripts/coverage.sh` (one full via_ir build takes ~30 min on
  this 4-core runner), Quint/SPEC_MAP (the LE rows are
  `<pending-init-sync>`, no new state or handler), `forge build --sizes`
  (`LiquidationEngine` is far under EIP-170, and the change adds one
  SUB and one ADD).
- `--gas-limit 30000000` cannot run this suite: the test contract's own
  deployment runs out of gas at that limit (constructor OOG). The repo
  default (`block_gas_limit` in `foundry.toml`) is used.

## Implications checked

- **Fee base (`_step9_feeTransfer`, `repayValue = creditPrice × repayTarget`).**
  The base becomes `r + f(L1)·(D0 − r)`. That is `r · (1 − f(L1))` more than
  before, the exact amount the keeper was under-billed. Upper bound: at par,
  `f(L)·D = (D − B·C)/(1 − B)`, so the new base equals
  `x − r·B/(1 − B) < x`. Here `x` is the base of the identical breach with
  no venue. The keeper is never billed more than the ordinary path. The
  `repayValue > collateralValue` clamp only fires at ≥100%, where
  `repayTarget == totalDebt` as before. The caller RATE is unchanged. It is
  still referenced to `L1`, while the recall-only lane uses `L0`. That
  asymmetry already existed and is out of scope.
- **Debt floor (`_getRepayQuantities`, `dMin` block).** `loanValue` is now
  the live debt value. The floor's three branches therefore compare the
  SALE chunk and the live debt with `dMin`, the same as for a fresh position
  at `(D0 − r, L1)` (Rust rs:485-499). Pre-fix, branch (b) could set
  `repayValue = dMin ≤ r` and sell nothing. BEHAVIOUR CHANGE for the owner:
  when live debt `< 2·dMin` and the restore chunk `< dMin`, the post-recall
  remainder is now sold in full (the floor's "repay all" branch).
- **Recall-only lane (STEP 2.5).** The call is unchanged:
  `_getRepayQuantities(p, p.totalDebt)` with `currentLtv = ltvPre`.
  `StableRecallCureKeeperPaid` and `VenueRecall_InstantLane` stay green.
- **≥100% branch.** The helper returns the live debt, so `repayTarget`
  is `totalDebt` as before.
