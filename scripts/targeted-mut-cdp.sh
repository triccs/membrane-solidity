#!/usr/bin/env bash
# Targeted mutation campaign: Cdp MONEY PATHS -- increaseDebt, repay,
# liquidate (+ partial / full close settlement), Invariant-B solvency assert,
# and the CdpInternal.insolvent / avgMaxLTV math they gate on. Hand-picked
# semantic mutants on the load-bearing lines only.
#
# Model: scripts/targeted-mut-w3.sh (in-place mutate -> run suite -> ALWAYS
# restore) inside the sparse compile sandbox of scripts/mut-sandbox-lib.sh.
# Not covered here: contracts/lib/CdpFixedRate.sol (mutation_campaign/CdpFixedRate).
#
# Kill criterion: KILLED iff the suite goes RED. Report: docs/MUT2-MONEY-PATHS-REPORT.md
set -u
cd "$(dirname "$0")/.."
source scripts/mut-sandbox-lib.sh
export FOUNDRY_INVARIANT_RUNS="${FOUNDRY_INVARIANT_RUNS:-32}"
export FOUNDRY_INVARIANT_DEPTH="${FOUNDRY_INVARIANT_DEPTH:-25}"

CD=contracts/Cdp.sol
CI=contracts/lib/CdpInternal.sol
BK="$(mktemp -d)"; cp "$CD" "$BK/CD.orig"; cp "$CI" "$BK/CI.orig"
restore () {
  cp "$BK/CD.orig" "$CD"; cp "$BK/CI.orig" "$CI"
  git diff --quiet -- "$CD" "$CI" || { echo "RESTORE FAILED"; exit 2; }
}
trap 'restore; rm -rf "$SBX"' EXIT

sbx_init cdp test/Cdp.t.sol test/Cdp.ltvGlide.t.sol test/LiquidationWiring.t.sol \
  test/LiquidationQueueWiring.t.sol test/SupplyCapDecimals.t.sol test/invariants/CdpInvariants.t.sol \
  test/regression/Bug03.t.sol test/CdpMoneyPathKill.t.sol

baseline

echo "===== Cdp._increaseDebt ====="
run_mut CD01_borrow_insolvent  "$CD" '        uint256[] memory prices = _resolvePrices(p);
        if (CdpInternal.insolvent(_loadMemPosition(p), prices)) {
            revert InsolventAfterAction();
        }
        uint256 totalDebt' '        uint256[] memory prices = _resolvePrices(p);
        if (false && CdpInternal.insolvent(_loadMemPosition(p), prices)) {
            revert InsolventAfterAction();
        }
        uint256 totalDebt'
run_mut CD02_borrow_min_ror    "$CD" 'if (totalDebt < debtMinimum) revert DebtBelowMinimum(totalDebt);' 'if (totalDebt < debtMinimum / 2) revert DebtBelowMinimum(totalDebt);'
run_mut CD03_borrow_ledger     "$CD" 'totalBorrowedAgainstAsset[borrowAsset] += amount;' 'totalBorrowedAgainstAsset[borrowAsset] += 0;'
run_mut CD04_borrow_capdebt    "$CD" 'supplyCaps[supplyCapIndex[borrowAsset] - 1].debt_total += amount;' 'supplyCaps[supplyCapIndex[borrowAsset] - 1].debt_total += 0;'
run_mut CD05_borrow_merge_amt  "$CD" 'segments[segLen - 1].amount += amount;' 'segments[segLen - 1].amount = amount;'
run_mut CD06_borrow_mint_to    "$CD" 'address mintTo = pegDebt ? address(this) : p.owner;' 'address mintTo = pegDebt ? address(this) : msg.sender;'
run_mut CD07_borrow_asset_pin  "$CD" '} else if (p.borrowAsset != borrowAsset) {' '} else if (false) {'

echo "===== Cdp.repay ====="
run_mut CD08_repay_clamp       "$CD" 'uint256 effectiveAmount = amount > currentDebt ? currentDebt : amount;' 'uint256 effectiveAmount = amount;'
run_mut CD09_repay_refund      "$CD" '            if (excess > 0) {
                Tokenfactory.send(cdt, msg.sender, excess);' '            if (false) {
                Tokenfactory.send(cdt, msg.sender, excess);'
run_mut CD10_repay_int_first   "$CD" 'uint256 interestPaid = p.pending_interest >= effectiveAmount ? effectiveAmount : p.pending_interest;' 'uint256 interestPaid = 0;'
run_mut CD11_repay_burn_prin   "$CD" 'Tokenfactory.burn(cdt, address(this), principalPortion);' 'Tokenfactory.burn(cdt, address(this), effectiveAmount);'
run_mut CD12_repay_int_debit   "$CD" 'p.pending_interest -= interestPaid;' 'p.pending_interest -= 0;'
run_mut CD13_repay_seg_drain   "$CD" '        // borrow-cap headroom.
        uint256 principalPaid = remaining;
        for (uint256 i = p.rate_segments.length; i > 0 && remaining > 0; --i) {
            CdpInternal.RateSegment storage seg = p.rate_segments[i - 1];
            if (seg.amount >= remaining) {
                seg.amount -= remaining;' '        // borrow-cap headroom.
        uint256 principalPaid = remaining;
        for (uint256 i = p.rate_segments.length; i > 0 && remaining > 0; --i) {
            CdpInternal.RateSegment storage seg = p.rate_segments[i - 1];
            if (seg.amount >= remaining) {
                seg.amount -= remaining / 2;'
run_mut CD14_repay_retire      "$CD" '        // [STEP 4: cross-organ bookkeeping]
        _retireDebt(principalPaid);
        totalBorrowedAgainstAsset[borrowAsset] = CdpInternal.satSub(totalBorrowedAgainstAsset[borrowAsset], principalPaid);
        if (supplyCapIndex[borrowAsset] != 0) {
            SupplyCap storage sc = supplyCaps[supplyCapIndex[borrowAsset] - 1];
            sc.debt_total = CdpInternal.satSub(sc.debt_total, principalPaid);
        }
        // [/STEP 4]

        // [STEP 5: debtMinimum post-decrement (audit M-5)]' '        // [STEP 4: cross-organ bookkeeping]
        _retireDebt(effectiveAmount);
        totalBorrowedAgainstAsset[borrowAsset] = CdpInternal.satSub(totalBorrowedAgainstAsset[borrowAsset], principalPaid);
        if (supplyCapIndex[borrowAsset] != 0) {
            SupplyCap storage sc = supplyCaps[supplyCapIndex[borrowAsset] - 1];
            sc.debt_total = CdpInternal.satSub(sc.debt_total, principalPaid);
        }
        // [/STEP 4]

        // [STEP 5: debtMinimum post-decrement (audit M-5)]'
run_mut CD15_repay_ledger      "$CD" '        _retireDebt(principalPaid);
        totalBorrowedAgainstAsset[borrowAsset] = CdpInternal.satSub(totalBorrowedAgainstAsset[borrowAsset], principalPaid);
        if (supplyCapIndex[borrowAsset] != 0) {
            SupplyCap storage sc = supplyCaps[supplyCapIndex[borrowAsset] - 1];
            sc.debt_total = CdpInternal.satSub(sc.debt_total, principalPaid);
        }
        // [/STEP 4]

        // [STEP 5: debtMinimum post-decrement (audit M-5)]' '        _retireDebt(principalPaid);
        totalBorrowedAgainstAsset[borrowAsset] = CdpInternal.satSub(totalBorrowedAgainstAsset[borrowAsset], effectiveAmount);
        if (supplyCapIndex[borrowAsset] != 0) {
            SupplyCap storage sc = supplyCaps[supplyCapIndex[borrowAsset] - 1];
            sc.debt_total = CdpInternal.satSub(sc.debt_total, principalPaid);
        }
        // [/STEP 4]

        // [STEP 5: debtMinimum post-decrement (audit M-5)]'
run_mut CD16_repay_dust_min    "$CD" '        if (remainingDebt > 0 && remainingDebt < debtMinimum) {
            revert DebtBelowMinimum(remainingDebt);
        }
        // [/STEP 5]

        emit Repaid(' '        if (remainingDebt > 0 && remainingDebt < 0) {
            revert DebtBelowMinimum(remainingDebt);
        }
        // [/STEP 5]

        emit Repaid('

echo "===== Cdp.liquidate (+ _closePositionFully / _applyPartialLiquidation) ====="
run_mut CD17_liq_solvent_gate  "$CD" 'if (!CdpInternal.insolvent(_loadMemPosition(p), prices)) {' 'if (false) {'
run_mut CD18_liq_grace_ror     "$CD" 'if (block.timestamp < graceEnds) {' 'if (block.timestamp < endTime) {'
run_mut CD19_liq_ltv_raise     "$CD" 'if (debtPost * cvPre > debtPre * CdpInternal.collateralValue(mpPost, _resolvePrices(p))) {' 'if (debtPost * cvPre > 2 * debtPre * CdpInternal.collateralValue(mpPost, _resolvePrices(p))) {'
run_mut CD20_liq_recall_net    "$CD" 'rRepaid > _recalledDebtThisLiq ? rRepaid - _recalledDebtThisLiq : 0;' 'rRepaid;'
run_mut CD21_liq_full_vs_part  "$CD" '} else if (fully && !frozen) {' '} else if (fully || !frozen) {'
run_mut CD22_partial_int_first "$CD" '        uint256 principalRepaid = remaining;' '        uint256 principalRepaid = debtRepaid;'
run_mut CD23_partial_retire    "$CD" '_retireDebt(principalRepaid);' '_retireDebt(debtRepaid);'
run_mut CD24_partial_no_raise  "$CD" 'if (rem > orig) rem = orig; // never increase' '// (mutant) clamp dropped'
run_mut CD25_partial_seized    "$CD" '            uint256 seized = orig - rem;
            if (seized > 0) {' '            uint256 seized = orig - rem;
            if (false) {'
run_mut CD26_full_principal    "$CD" 'uint256 principalPortion = prevDebt > p.pending_interest ? prevDebt - p.pending_interest : 0;' 'uint256 principalPortion = prevDebt;'
run_mut CD27_full_retire       "$CD" '_retireDebt(principalPortion);' '_retireDebt(0);'
run_mut CD28_full_exists       "$CD" '        delete p.collateral_assets;

        delete _affiliations[positionId];
        p.exists = false;' '        delete p.collateral_assets;

        delete _affiliations[positionId];
        p.exists = true;'

echo "===== Cdp Invariant-B (_assertPositionSolventPostOp / _ratioWorsened / _solvencyPair) ====="
run_mut CD29_invB_solvent_ror  "$CD" 'if (debtValueUSD <= collateralBackedUSD) return; // solvent' 'if (debtValueUSD <= collateralBackedUSD * 2) return; // solvent'
run_mut CD30_invB_cross_mul    "$CD" 'return postDebt * preColl > preDebt * postColl;' 'return postDebt * postColl > preDebt * preColl;'
run_mut CD31_invB_ror          "$CD" 'return postDebt * preColl > preDebt * postColl;' 'return postDebt * preColl >= preDebt * postColl;'
run_mut CD32_invB_postcoll0    "$CD" 'return preColl != 0 || postDebt > preDebt;' 'return postDebt > preDebt;'
run_mut CD33_invB_precoll0     "$CD" 'return preDebt == 0;' 'return false;'
run_mut CD34_invB_ltv_weight   "$CD" '            uint256 collateralValueAtMaxLtv = MembraneMath.mulRatio(
                MembraneMath.mulRatio(c.asset_amount, price, MembraneConstants.DECIMAL_FRACTIONAL),
                maxLtv,' '            uint256 collateralValueAtMaxLtv = MembraneMath.mulRatio(
                MembraneMath.mulRatio(c.asset_amount, price, MembraneConstants.DECIMAL_FRACTIONAL),
                MembraneConstants.DECIMAL_FRACTIONAL,'

echo "===== CdpInternal.insolvent / avgMaxLTV ====="
run_mut CI01_insolvent_ror     "$CI" 'return ratio > avgMaxLTV(p, prices);' 'return ratio >= avgMaxLTV(p, prices);'
run_mut CI02_insolvent_nocv    "$CI" 'if (cv == 0) return debt > 0;' 'if (cv == 0) return false;'
run_mut CI03_avgltv_weight     "$CI" 'weighted += MembraneMath.mulRatio(p.collateral_assets[i].max_LTV, assetV, cv);' 'weighted += p.collateral_assets[i].max_LTV;'

restore
echo "================================================================"
echo "Cdp: KILLED=$KILLS  SURVIVED=$SURV  SETUP/COMPILE-FAIL=$SETUPF"
