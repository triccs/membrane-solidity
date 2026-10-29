#!/usr/bin/env bash
# Targeted mutation campaign: LiqQueue MONEY PATHS -- submitBid admission,
# retractBid payout, liquidate allocation (lowest premium first, pro-rata
# collateral, refund of unallocated collateral), claimLiquidations payout,
# and the P/S accrual math (_calculateRemainingBid / _calculateLiquidatedCollateral
# / _slotView / _recordDraw / _processWaitingBids).
#
# Model: scripts/targeted-mut-w3.sh inside the sparse compile sandbox of
# scripts/mut-sandbox-lib.sh. No prior LiqQueue campaign exists.
#
# Kill criterion: KILLED iff the suite goes RED. Report: docs/MUT2-MONEY-PATHS-REPORT.md
set -u
cd "$(dirname "$0")/.."
source scripts/mut-sandbox-lib.sh
export FOUNDRY_INVARIANT_RUNS="${FOUNDRY_INVARIANT_RUNS:-32}"
export FOUNDRY_INVARIANT_DEPTH="${FOUNDRY_INVARIANT_DEPTH:-25}"

LQ=contracts/LiqQueue.sol
BK="$(mktemp -d)"; cp "$LQ" "$BK/LQ.orig"
restore () { cp "$BK/LQ.orig" "$LQ"; git diff --quiet -- "$LQ" || { echo "RESTORE FAILED $LQ"; exit 2; }; }
trap 'restore; rm -rf "$SBX"' EXIT

sbx_init lq test/LiqQueue.t.sol test/LiqQueueDeferredDifferential.t.sol test/invariants/LiqQueueInvariants.t.sol \
  test/LiqQueueMoneyPathKill.t.sol

# Gas-threshold test: measured with the optimizer ON; red under the
# optimizer-off sandbox on canonical code, so it cannot be a kill witness.
GAS_SKIP=(--no-match-test 'test_LiqQueue_D15_DrawAfterFold_CostsTheSameAsDrawWithoutFold')
MUT_FORGE_ARGS=("${GAS_SKIP[@]}")
baseline

echo "===== LiqQueue.submitBid ====="
run_mut LQ01_min_bid           "$LQ" 'if (bidAmount < config.minimumBid) revert BidTooSmall(bidAmount, config.minimumBid);' 'if (bidAmount < config.minimumBid / 2) revert BidTooSmall(bidAmount, config.minimumBid);'
run_mut LQ02_premium_cap       "$LQ" 'if (liqPremium_ > q.maxPremium) revert PremiumAboveMax(liqPremium_, q.maxPremium);' 'if (liqPremium_ > q.maxPremium + 1) revert PremiumAboveMax(liqPremium_, q.maxPremium);'
run_mut LQ03_fits_active       "$LQ" 'bool fitsActive = s.totalBidAmount + bidAmount < q.bidThreshold + config.minimumBid;' 'bool fitsActive = true;'
run_mut LQ04_active_total      "$LQ" '            uint256 newTotal_ = uint256(s.totalBidAmount) + bidAmount;' '            uint256 newTotal_ = uint256(s.totalBidAmount);'
run_mut LQ05_pull_amount       "$LQ" '_move(OP_PULL_ORDINARY, uint256(uint160(msg.sender)), 0, bidAmount);' '_move(OP_PULL_ORDINARY, uint256(uint160(msg.sender)), 0, bidAmount / 2);'
run_mut LQ06_bid_id_advance    "$LQ" 'q.currentBidId = bidId + 1;' 'q.currentBidId = bidId;'

echo "===== LiqQueue.retractBid ====="
run_mut LQ07_retract_owner     "$LQ" '        Bid storage b = loc.waiting ? s.waitingBids[idx] : s.bids[idx];
        if (b.user != msg.sender) revert NotBidOwner(msg.sender, b.user);' '        Bid storage b = loc.waiting ? s.waitingBids[idx] : s.bids[idx];'
run_mut LQ08_retract_clamp     "$LQ" 'retracted = (amount == 0 || amount > available) ? available : amount;' 'retracted = amount == 0 ? available : amount;'
run_mut LQ09_retract_dust      "$LQ" 'if (residue > 0 && residue < config.minimumBid) {' 'if (residue > 0 && residue < 0) {'
run_mut LQ10_retract_total     "$LQ" 's.totalBidAmount = uint224(uint256(s.totalBidAmount) - retracted);' 's.totalBidAmount = uint224(uint256(s.totalBidAmount));'
run_mut LQ11_retract_pay_coll  "$LQ" '            collateralToSend = b.pendingLiquidatedCollateral;
            b.pendingLiquidatedCollateral = 0;' '            collateralToSend = 0;
            b.pendingLiquidatedCollateral = 0;'
run_mut LQ12_retract_accrue    "$LQ" '        if (!loc.waiting) {
            _accrueBid(b, bidFor, loc.premium, s);
            collateralToSend' '        if (!loc.waiting) {
            collateralToSend'

echo "===== LiqQueue.liquidate allocation ====="
run_mut LQ13_want_clamp        "$LQ" 'uint256 wantTotal = maxAmount < supply ? maxAmount : supply;' 'uint256 wantTotal = maxAmount;'
run_mut LQ14_slot_coll_prorata "$LQ" 'uint256 slotCollateral = OZMath.mulDiv(sentAmount, f.consume, wantTotal);' 'uint256 slotCollateral = OZMath.mulDiv(sentAmount, f.consume, supply);'
run_mut LQ15_budget_debit      "$LQ" '            cdtBudget -= f.consume;' '            cdtBudget -= f.consume / 2;'
run_mut LQ16_refund_unalloc    "$LQ" '        if (collateralAllocated < sentAmount && address(collToken) != address(0)) {' '        if (false && collateralAllocated < sentAmount && address(collToken) != address(0)) {'
run_mut LQ17_burn_consumed     "$LQ" '_move(OP_BURN_CONSUMED, cdtConsumed - vw.virtFilled - vw.phyFilled, vw.phyFilled, vw.virtFilled);' '_move(OP_BURN_CONSUMED, 0, vw.phyFilled, vw.virtFilled);'
run_mut LQ18_premium_order     "$LQ" 'for (uint256 p = 0; p <= mp && cdtBudget > 0; ++p) {' 'for (uint256 p = mp; p <= mp && cdtBudget > 0; ++p) {'
run_mut LQ19_slot_consume_min  "$LQ" 'f.consume = f.slotTotal < cdtBudget ? f.slotTotal : cdtBudget;' 'f.consume = f.slotTotal;'
run_mut LQ20_waiting_promote   "$LQ" '            if ((wm >> p) & 1 == 0) continue;
            _processWaitingBids(asset, p);' '            if ((wm >> p) & 1 == 0) continue;'

echo "===== LiqQueue.claimLiquidations ====="
run_mut LQ21_claim_owner       "$LQ" '            Bid storage b = s.bids[idx];
            if (b.user != msg.sender) revert NotBidOwner(msg.sender, b.user);' '            Bid storage b = s.bids[idx];'
run_mut LQ22_claim_zero_owed   "$LQ" '            } else if (owed > 0) {
                b.pendingLiquidatedCollateral = 0;' '            } else if (owed > 0) {'
run_mut LQ23_claim_dup_ids     "$LQ" 'if (bidId <= lastId) revert BidIdsNotStrictlyIncreasing();' 'if (bidId < lastId) revert BidIdsNotStrictlyIncreasing();'
run_mut LQ24_claim_aggr_zero   "$LQ" '            claimableCollateral[asset][msg.sender] = 0;
            total += aggregate;' '            total += aggregate;'
run_mut LQ25_claim_pay         "$LQ" '_move(OP_PAY_COLLATERAL, uint256(uint160(address(token))), uint256(uint160(msg.sender)), total);' '_move(OP_PAY_COLLATERAL, uint256(uint160(address(token))), uint256(uint160(msg.sender)), total / 2);'

echo "===== LiqQueue P/S accrual math ====="
run_mut LQ26_remaining_ratio   "$LQ" '            // bid.rs:869-870 — no scale bump.
            remaining = OZMath.mulDiv(b.amount, v.product, b.productSnapshot);' '            // bid.rs:869-870 — no scale bump.
            remaining = b.amount;'
run_mut LQ27_remaining_scale   "$LQ" '            remaining = scaled / SCALE_FACTOR;' '            remaining = scaled;'
run_mut LQ28_epoch_wipe        "$LQ" '        if (v.epoch != b.epochSnapshot) return (0, 0);
        // scale_diff' '        // scale_diff'
run_mut LQ29_liq_portion       "$LQ" 'liquidated = OZMath.mulDiv(b.amount, totalPortion, b.productSnapshot);' 'liquidated = OZMath.mulDiv(b.amount, firstPortion, b.productSnapshot);'
run_mut LQ30_second_portion    "$LQ" 'secondPortion = (nextScaleSum - referenceSum) / SCALE_FACTOR;' 'secondPortion = nextScaleSum - referenceSum;'
run_mut LQ31_sum_update        "$LQ" 'if (pendColl > 0 && pre > 0) v.sum += OZMath.mulDiv(pendColl, v.product, pre);' 'if (pendColl > 0 && pre > 0) v.sum += pendColl;'
run_mut LQ32_product_update    "$LQ" 'uint256 newProduct = OZMath.mulDiv(v.product, v.total, pre);' 'uint256 newProduct = v.product;'
run_mut LQ33_draw_total        "$LQ" '        uint256 newTotal = cur - c;' '        uint256 newTotal = cur;'
run_mut LQ34_draw_cumcoll      "$LQ" 'uint256 nk = uint256(s.cumColl) + k;' 'uint256 nk = uint256(s.cumColl);'
run_mut LQ35_accrue_credit     "$LQ" 'if (liquidated > 0) b.pendingLiquidatedCollateral += liquidated;' 'if (liquidated > 0) b.pendingLiquidatedCollateral = liquidated;'
run_mut LQ36_wait_elapsed      "$LQ" 'bool waitElapsed = w.waitEnd <= block.timestamp;' 'bool waitElapsed = true;'

restore
echo "================================================================"
echo "LiqQueue: KILLED=$KILLS  SURVIVED=$SURV  SETUP/COMPILE-FAIL=$SETUPF"
