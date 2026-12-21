#!/usr/bin/env bash
# Targeted mutation campaign: Transmuter MONEY PATHS (swap / fee / LP-floor /
# cap / LP entry+exit share math). Hand-picked semantic mutants on the
# load-bearing lines only, not the whole contract. Model:
# scripts/targeted-mut-w3.sh (in-place mutate -> run suite -> ALWAYS restore),
# run inside a sparse compile sandbox (scripts/mut-sandbox-lib.sh) because a
# full-tree via_ir rebuild is ~7 min/mutant.
#
# Not re-mutated here (already covered by scripts/targeted-mut-deployvault.sh):
#   P-19 `reserved = seniorRefillEscrow` swap bound, `_effectiveCdtTargetRatio`.
#
# Kill criterion: KILLED iff the suite goes RED. Report: docs/MUT2-MONEY-PATHS-REPORT.md
set -u
cd "$(dirname "$0")/.."
source scripts/mut-sandbox-lib.sh
export FOUNDRY_INVARIANT_RUNS="${FOUNDRY_INVARIANT_RUNS:-32}"
export FOUNDRY_INVARIANT_DEPTH="${FOUNDRY_INVARIANT_DEPTH:-25}"

TM=contracts/Transmuter.sol
BK="$(mktemp -d)"; cp "$TM" "$BK/TM.orig"
restore () { cp "$BK/TM.orig" "$TM"; git diff --quiet -- "$TM" || { echo "RESTORE FAILED $TM"; exit 2; }; }
trap 'restore; rm -rf "$SBX"' EXIT

sbx_init tm test/Transmuter.t.sol test/TransmuterDrawTracker.t.sol test/TransmuterPairedDecimals.t.sol \
  test/TransmuterGlobalSenior.t.sol test/TransmuterW6.t.sol test/Hp50SharedPrincipal.t.sol \
  test/invariants/TransmuterInvariants.t.sol test/TransmuterMoneyPathKill.t.sol

baseline

echo "===== Transmuter._transmuteCore: gate / fee / LP floor / 1:1 math / balance checks ====="
run_mut TM01_gate_lor        "$TM" 'if (cdtIn && gated) {' 'if (cdtIn || gated) {'
run_mut TM02_fee_mul         "$TM" 'fee = (amount * uf) / MembraneConstants.DECIMAL_FRACTIONAL;' 'fee = (amount + uf) / MembraneConstants.DECIMAL_FRACTIONAL;'
run_mut TM03_fee_net         "$TM" 'effectiveOffered = amount - fee;' 'effectiveOffered = amount;'
run_mut TM04_fee_cap_ror     "$TM" 'if (uf >= MembraneConstants.DECIMAL_FRACTIONAL) revert UsageFeeBlocks();' 'if (uf > MembraneConstants.DECIMAL_FRACTIONAL) revert UsageFeeBlocks();'
run_mut TM05_exempt_cdp      "$TM" '|| msg.sender == config.cdp_contract
            || msg.sender == address(this);' '|| msg.sender == address(this);'
run_mut TM06_utilfee_dir     "$TM" 'uint256 uf = (!cdtIn && publicPath)' 'uint256 uf = (cdtIn && publicPath)'
run_mut TM07_floor_ror       "$TM" 'if (cumulativePairedSwappedIn + effectiveOffered > cumulativePairedDeposited) {' 'if (cumulativePairedSwappedIn + effectiveOffered >= cumulativePairedDeposited) {'
run_mut TM08_floor_gross     "$TM" 'if (cumulativePairedSwappedIn + effectiveOffered > cumulativePairedDeposited) {' 'if (cumulativePairedSwappedIn > cumulativePairedDeposited) {'
run_mut TM09_floor_public    "$TM" 'if (!cdtIn && publicPath && cumulativePairedDeposited > 0) {' 'if (!cdtIn && cumulativePairedDeposited > 0) {'
run_mut TM10_scale_dir       "$TM" 'received = cdtIn ? effectiveOffered / pairedScale : effectiveOffered * pairedScale;' 'received = cdtIn ? effectiveOffered * pairedScale : effectiveOffered / pairedScale;'
run_mut TM11_paired_bal_ror  "$TM" 'if (pairedBal < received) revert InsufficientPairedBalance();' 'if (pairedBal > received) revert InsufficientPairedBalance();'
run_mut TM12_cdt_avail_ror   "$TM" 'if (cdtAvail < received) revert InsufficientPairedBalance();' 'if (cdtAvail <= received) revert InsufficientPairedBalance();'
run_mut TM13_accum_drop      "$TM" 'cumulativePairedSwappedIn += effectiveOffered; // USDC actually entering (paired - fee)' '// (mutant) accumulator dropped'
run_mut TM14_accum_gross     "$TM" 'cumulativePairedSwappedIn += effectiveOffered; // USDC actually entering (paired - fee)' 'cumulativePairedSwappedIn += amount;'
run_mut TM15_venue_deployed  "$TM" 'deployedPairedAsset += received;' 'deployedPairedAsset += amount;'
run_mut TM16_venue_return    "$TM" 'if (amount >= deployedPairedAsset) deployedPairedAsset = 0;
                else deployedPairedAsset -= amount;' 'if (amount >= deployedPairedAsset) deployedPairedAsset = 0;'

echo "===== Transmuter._distributeFeeFromSwap ====="
run_mut TM17_fee_split_mul   "$TM" 'uint256 toSend = (fee * config.revenue_distributor_fee_percentage)' 'uint256 toSend = (fee + config.revenue_distributor_fee_percentage)'
run_mut TM18_fee_remainder   "$TM" 'uint256 remainder = fee - toSend;' 'uint256 remainder = fee;'
run_mut TM19_fee_denom_swap  "$TM" 'IERC20 tok = cdtIn ? cdt : pairedAsset;' 'IERC20 tok = cdtIn ? pairedAsset : cdt;'
run_mut TM20_fee_local_side  "$TM" '            if (cdtIn) {
                undistributedFees += fee;' '            if (!cdtIn) {
                undistributedFees += fee;'

echo "===== Transmuter._currentUtilizationFeeWad (HP-13 curve) ====="
run_mut TM21_util_square     "$TM" 'uint256 uSq = MembraneMath.mulRatio(u, u, wad); // u²/1e18, WAD' 'uint256 uSq = u; // (mutant) linear'
run_mut TM22_util_base_add   "$TM" 'return baseFee + MembraneMath.mulRatio(maxFee - baseFee, uSq, wad);' 'return MembraneMath.mulRatio(maxFee - baseFee, uSq, wad);'
run_mut TM23_util_clamp      "$TM" 'if (u > wad) u = wad; // defensive clamp (floor guarantees u ≤ 1e18)' '// (mutant) clamp dropped'

echo "===== Transmuter.drawForVault / retireForVault (HP-12/23 budget) ====="
run_mut TM24_retire_budget   "$TM" 'if (retiredAfter > drawnOf[msg.sender]) {' 'if (retiredAfter > drawnOf[msg.sender] + usdcIn) {'
run_mut TM25_draw_credit     "$TM" 'drawnOf[msg.sender] += usdcOut; // paired units' 'drawnOf[msg.sender] += cdtIn; // paired units'
run_mut TM26_retire_commit   "$TM" 'retiredOf[msg.sender] = retiredAfter;' 'retiredOf[msg.sender] = retiredOf[msg.sender];'

echo "===== Transmuter.enterVault (cap / side totals / LP floor accumulator) ====="
run_mut TM27_cap_ror         "$TM" 'if (pairedAfter == 0 || cdtAfter * 1e18 > cap * pairedAfter) {' 'if (pairedAfter == 0 || cdtAfter * 1e18 < cap * pairedAfter) {'
run_mut TM28_cap_paired_side "$TM" 'uint256 pairedAfter = pairedSideTotal + (funds - fundsCdt);' 'uint256 pairedAfter = pairedSideTotal + funds;'
run_mut TM29_sum_check       "$TM" 'if (sumCheck != funds) revert WindowMalformed();' 'if (sumCheck > funds) revert WindowMalformed();'
run_mut TM30_lp_accum        "$TM" 'cumulativePairedDeposited += fundsPaired; // anti-depeg accumulator (monotone)' 'cumulativePairedDeposited += funds;'
run_mut TM31_paired_scale    "$TM" 'uint256 funds = fundsCdt + fundsPaired * pairedScale;' 'uint256 funds = fundsCdt + fundsPaired;'

echo "===== Transmuter._creditTranche / _burnShares (LP share math) ====="
run_mut TM32_mint_ratio      "$TM" 'newShares = (amount * supply) / den;' 'newShares = (amount * den) / supply;'
run_mut TM33_wipe_guard      "$TM" 'if (den * MIN_MINT_PRICE_INV < supply) revert TrancheWiped(asset, junior);' 'if (den * MIN_MINT_PRICE_INV > supply) revert TrancheWiped(asset, junior);'
run_mut TM34_burn_ratio      "$TM" 'stake = (vt * ts.total_staked) / ts.vault_token_supply;' 'stake = (vt * ts.vault_token_supply) / ts.total_staked;'
run_mut TM35_burn_shares_ror "$TM" 'if (vt > userBal) revert InsufficientShares(vt, userBal);' 'if (vt > userBal + 1) revert InsufficientShares(vt, userBal);'

echo "===== Transmuter.exitVault payout split + _shrinkSideTotals ====="
run_mut TM36_exit_shortfall  "$TM" 'if (available < stake) revert ExitPayoutShortfall(stake, available);' 'if (available < stake / 2) revert ExitPayoutShortfall(stake, available);'
run_mut TM37_exit_prop       "$TM" 'cdtOut = (stake * cdtFree) / available;' 'cdtOut = (stake * pairedVal) / available;'
run_mut TM38_exit_escrow     "$TM" '                uint256 reserved = seniorRefillEscrow;
                uint256 cdtFree = cdtBal > reserved ? cdtBal - reserved : 0;' '                uint256 reserved = 0;
                uint256 cdtFree = cdtBal > reserved ? cdtBal - reserved : 0;'
run_mut TM39_exit_paired_cap "$TM" 'if (pairedOut > pairedBal) pairedOut = pairedBal;' '// (mutant) paired clamp dropped'
run_mut TM40_shrink_cdtcut   "$TM" 'uint256 cdtCut = (amount * cdtSideTotal) / prevTotal;' 'uint256 cdtCut = (amount * pairedSideTotal) / prevTotal;'

restore
echo "================================================================"
echo "Transmuter: KILLED=$KILLS  SURVIVED=$SURV  SETUP/COMPILE-FAIL=$SETUPF"
