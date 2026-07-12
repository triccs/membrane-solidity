#!/usr/bin/env bash
# Targeted mutation check for the DeploymentVault (§11.8) critical
# assertions: clamps, delta delivery, guard placement, donation inertness,
# probe window, intent checkpoint, P-19 Transmuter bound, upgrade gate.
# L7 gate: every mutant must be KILLED.
set -u
cd "$(dirname "$0")/.."
FB=contracts/vaults/DeploymentVaultBase.sol
FT=contracts/Transmuter.sol
FU=contracts/lib/UpgradeDelay.sol
FY=contracts/vaults/DeploymentVaultYearnV2.sol
cp "$FB" /tmp/DVBase.orig
cp "$FT" /tmp/Transmuter.orig
cp "$FU" /tmp/UpgradeDelay.orig
cp "$FY" /tmp/DVYearn.orig

restore () { cp /tmp/DVBase.orig "$FB"; cp /tmp/Transmuter.orig "$FT"; cp /tmp/UpgradeDelay.orig "$FU"; cp /tmp/DVYearn.orig "$FY"; }

apply () { python3 - "$1" "$2" "$3" <<'PY'
import sys
f,find,repl=sys.argv[1],sys.argv[2],sys.argv[3]
s=open(f).read(); assert find in s, "NOT FOUND: %r"%find
open(f,'w').write(s.replace(find,repl,1))
PY
}

run_mut () { # name file find repl test
  restore
  apply "$2" "$3" "$4" || { echo "SETUP-FAIL $1"; return; }
  if forge test --match-test "$5" >/tmp/mdv_$1.log 2>&1; then
    echo "SURVIVED  $1  ('$5' still passed)"
  else
    echo "KILLED    $1  ('$5' failed as expected)"
  fi
}

echo "== DeploymentVault §11.8 mutation campaign =="

run_mut retrievable_claim_cap "$FB" \
  'uint256 liquid = _liquidCdt();
        return claim < liquid ? claim : liquid;' \
  'uint256 liquid = _liquidCdt();
        return liquid;' \
  test_retrievable_neverExceedsUserClaim

run_mut repay_target_clamp "$FB" \
  'uint256 target = amount < claim ? amount : claim;' \
  'uint256 target = amount;' \
  test_repay_cappedAtUserClaim_neverTouchesOthers

run_mut repay_delta_theft "$FB" \
  'cdt.safeTransfer(msg.sender, sent);' \
  'cdt.safeTransfer(msg.sender, sent / 2);' \
  test_repay_cdtVault_fullRecall_deliversToLE

run_mut withdraw_guard_drop "$FB" \
  'function withdraw(uint256 assets, address receiver, address owner_)
        public
        override
        nonReentrant
        rateAssured' \
  'function withdraw(uint256 assets, address receiver, address owner_)
        public
        override
        rateAssured' \
  test_matrix_views_conservativeUnderReentrancy

run_mut donation_pricing "$FB" \
  'return idleLedger + cdtBufferLedger + _venueTotalSafe();' \
  'return IERC20(asset()).balanceOf(address(this)) + cdtBufferLedger + _venueTotalSafe();' \
  test_donation_isInertToRateAndLedgers

run_mut divest_window_drop "$FB" \
  'if (probeFailedSince == 0 || block.timestamp - probeFailedSince < DIVEST_TRIGGER_WINDOW)' \
  'if (probeFailedSince == 0)' \
  test_emergencyDivest_requiresSustainedProbeFailure

run_mut intent_checkpoint_zero "$FB" \
  'it.lastConversionRate = _rate();' \
  'it.lastConversionRate = 0;' \
  test_setIntent_checkpointsCurrentRate

run_mut p19_escrow_bound_drop "$FT" \
  'uint256 reserved = seniorRefillEscrow;
            uint256 cdtAvail = cdtBal > reserved' \
  'uint256 reserved = 0;
            uint256 cdtAvail = cdtBal > reserved' \
  test_transmute_seniorEscrowNeverSwappable

run_mut p19_target_floor_drop "$FT" \
  'return minTarget > target ? minTarget : target;' \
  'return target;' \
  test_alignment_effectiveTargetFloorFromDeployedPaired

run_mut upgrade_gate_drop "$FU" \
  'if (pending == address(0) || newImplementation != pending) {' \
  'if (false) {' \
  test_upgrade_requiresAnnounceAndDelay

run_mut yearn_share_round_down "$FY" \
  'uint256 shares = (amount * ppsScale + pps - 1) / pps;' \
  'uint256 shares = (amount * ppsScale) / pps;' \
  test_withdraw_shareConversionRoundsAgainstVault

run_mut yearn_idle_cap_drop "$FY" \
  'uint256 position = _venueTotal();
        uint256 idle = IERC20(asset()).balanceOf(address(yVault));
        return position < idle ? position : idle;' \
  'uint256 position = _venueTotal();
        return position;' \
  test_venueLiquid_capsAtYVaultIdleFunds

restore
echo "== restored =="
