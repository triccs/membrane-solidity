#!/usr/bin/env bash
# Targeted mutation campaign for the W3 curator/redemption MONEY PATHS only
# (not whole contracts). Mirrors scripts/targeted-mut-deployvault.sh: back the
# canonical files up, apply one hand-picked semantic mutant in place, run the
# relevant suite, print KILLED/SURVIVED, and ALWAYS restore.
#
# Targets (per the W3 verification-gap G6 brief):
#   - RedemptionEngine._walk (AUM pro-rata, slash-on-shortfall, G2 remaining-=got)
#     + cancelClaim / _assertSolvent
#   - CuratorRegistry._refreshAvoidanceRate (3% de-minimis floor, lowest-
#     qualifying-bucket scan) + slash
#   - CuratorVault.serveRedemption (USDC-serve + cdtKeep G2 sizing) + _checkHeldLedgers
#
# A mutant is KILLED iff the suite goes RED. Survivors are triaged in
# docs/W3-MUTATION-REPORT.md.
set -u
export PATH="$HOME/.foundry/bin:$PATH"
cd "$(dirname "$0")/.."

RE=contracts/RedemptionEngine.sol
CR=contracts/CuratorRegistry.sol
CV=contracts/vaults/CuratorVault.sol

BK=/private/tmp/claude-501/-Users-EBmic-membrane-solidity/18985d32-a74f-4600-b3c5-5443c1f1e0b9/scratchpad/w3mut
mkdir -p "$BK"
cp "$RE" "$BK/RE.orig"; cp "$CR" "$BK/CR.orig"; cp "$CV" "$BK/CV.orig"
restore () { cp "$BK/RE.orig" "$RE"; cp "$BK/CR.orig" "$CR"; cp "$BK/CV.orig" "$CV"; }
trap restore EXIT

NOFORK='OracleAdaptersTest|DeploymentVaultL0ConformanceTest|RouteHealthTest'
KILLS=0; SURV=0

apply () { python3 - "$1" "$2" "$3" <<'PY'
import sys
f,find,repl=sys.argv[1],sys.argv[2],sys.argv[3]
s=open(f).read()
assert find in s, "NOT FOUND in %s: %r"%(f,find)
open(f,'w').write(s.replace(find,repl,1))
PY
}

# run_mut <id> <file> <glob> <find> <repl>
run_mut () {
  restore
  if ! apply "$2" "$4" "$5" 2>/tmp/w3mut_setup.txt; then
    echo "SETUP-FAIL $1 :: $(cat /tmp/w3mut_setup.txt)"; return
  fi
  if forge test --match-path "$3" --no-match-contract "$NOFORK" -q >/tmp/w3mut_$1.log 2>&1; then
    echo "SURVIVED  $1"; SURV=$((SURV+1))
  else
    echo "KILLED    $1"; KILLS=$((KILLS+1))
  fi
}

REGLOB='test/RedemptionEngine*.t.sol'
CRGLOB='test/CuratorRegistry.t.sol'
CVGLOB='test/CuratorVault.t.sol'

echo "===== RedemptionEngine._walk / cancelClaim / _assertSolvent ====="
run_mut RE01_g2_leak            "$RE" "$REGLOB" 'remaining -= got;' 'remaining -= take;'
run_mut RE02_prorata_mul        "$RE" "$REGLOB" 'uint256 share = (bucketNeed * aums[i]) / totalAum;' 'uint256 share = (bucketNeed + aums[i]) / totalAum;'
run_mut RE03_prorata_div        "$RE" "$REGLOB" 'uint256 share = (bucketNeed * aums[i]) / totalAum;' 'uint256 share = (bucketNeed * aums[i]) * totalAum;'
run_mut RE04_take_by_aum        "$RE" "$REGLOB" 'uint256 take = share < aums[i] ? share : aums[i];' 'uint256 take = share > aums[i] ? share : aums[i];'
run_mut RE05_take_by_remaining  "$RE" "$REGLOB" 'if (take > remaining) take = remaining;' 'if (take < remaining) take = remaining;'
run_mut RE06_slash_cond         "$RE" "$REGLOB" 'if (got < take) {' 'if (got > take) {'
run_mut RE07_slash_amount       "$RE" "$REGLOB" 'registry.slash(vault, take - got);' 'registry.slash(vault, got);'
run_mut RE08_walk_hi_bound      "$RE" "$REGLOB" 'for (uint256 b = lo; b <= hi && walked < cap && remaining > 0; ++b) {' 'for (uint256 b = lo; b < hi && walked < cap && remaining > 0; ++b) {'
run_mut RE09_maxvaults_cap      "$RE" "$REGLOB" 'uint256 cap = maxVaults < MAX_WALK ? maxVaults : MAX_WALK;' 'uint256 cap = maxVaults > MAX_WALK ? maxVaults : MAX_WALK;'
run_mut RE10_exposed_skip       "$RE" "$REGLOB" 'if (!registry.redemptionExposed(vault)) continue;' 'if (registry.redemptionExposed(vault)) continue;'
run_mut RE11_cancel_ledger      "$RE" "$REGLOB" 'claimedCdt -= refunded;' 'claimedCdt += refunded;'
run_mut RE12_solvent_ror        "$RE" "$REGLOB" 'if (held < claimedCdt) revert LedgerBalanceMismatch(held, claimedCdt);' 'if (held > claimedCdt) revert LedgerBalanceMismatch(held, claimedCdt);'

echo "===== CuratorRegistry._refreshAvoidanceRate / slash ====="
run_mut CR01_deminimis_scale    "$CR" "$CRGLOB" 'uint256 minAum = (_totalExposedAum * MIN_AUM_DISCOVERY_BPS) / 10_000;' 'uint256 minAum = (_totalExposedAum * MIN_AUM_DISCOVERY_BPS) * 10_000;'
run_mut CR02_dust_ror           "$CR" "$CRGLOB" 'if (aum == 0 || aum < minAum) continue;' 'if (aum == 0 || aum > minAum) continue;'
run_mut CR03_dust_lor           "$CR" "$CRGLOB" 'if (aum == 0 || aum < minAum) continue;' 'if (aum == 0 && aum < minAum) continue;'
run_mut CR04_exposed_filter     "$CR" "$CRGLOB" 'if (!redemptionExposed[v]) continue; // HP-35: CDT vaults excluded' 'if (redemptionExposed[v]) continue; // HP-35: CDT vaults excluded'
run_mut CR05_weighted_mul       "$CR" "$CRGLOB" 'weightedNumerator += realizedRate(v) * aum;' 'weightedNumerator += realizedRate(v) + aum;'
run_mut CR06_avoidance_div      "$CR" "$CRGLOB" '_lastAvoidanceRate = weightedNumerator / totalAum;' '_lastAvoidanceRate = weightedNumerator * totalAum;'
run_mut CR07_slash_cap_aor      "$CR" "$CRGLOB" 'uint256 cap = bond / SLASH_DIVISOR;' 'uint256 cap = bond * SLASH_DIVISOR;'
run_mut CR08_slash_cap_ror      "$CR" "$CRGLOB" 'slashed = failedAmount > cap ? cap : failedAmount;' 'slashed = failedAmount < cap ? cap : failedAmount;'
run_mut CR09_slash_debit_aor    "$CR" "$CRGLOB" 'bondOf[vault] = bond - slashed;' 'bondOf[vault] = bond + slashed;'

echo "===== CuratorVault.serveRedemption / _checkHeldLedgers ====="
run_mut CV01_cdtkeep_g2         "$CV" "$CVGLOB" 'uint256 cdtKeep = usdcServed < cdtIn ? usdcServed : cdtIn;' 'uint256 cdtKeep = usdcServed > cdtIn ? usdcServed : cdtIn;'
run_mut CV02_asset_eq           "$CV" "$CVGLOB" '// G9: deliver USDC.
        if (asset() == usdc) {' '// G9: deliver USDC.
        if (asset() != usdc) {'
run_mut CV03_serve_cap          "$CV" "$CVGLOB" 'usdcServed = usdcRequested < idleLedger ? usdcRequested : idleLedger;' 'usdcServed = usdcRequested > idleLedger ? usdcRequested : idleLedger;'
run_mut CV04_buffer_credit      "$CV" "$CVGLOB" 'cdtBufferLedger += cdtKeep;' 'cdtBufferLedger -= cdtKeep;'
run_mut CV05_guard_cdt_ror      "$CV" "$CVGLOB" 'if (cdtHeld < cdtBufferLedger) revert HeldLedgerMismatch(cdtHeld, cdtBufferLedger);' 'if (cdtHeld > cdtBufferLedger) revert HeldLedgerMismatch(cdtHeld, cdtBufferLedger);'
run_mut CV06_guard_asset_ror    "$CV" "$CVGLOB" 'if (assetHeld < idleLedger) revert HeldLedgerMismatch(assetHeld, idleLedger);' 'if (assetHeld > idleLedger) revert HeldLedgerMismatch(assetHeld, idleLedger);'

restore
echo "================================================================"
echo "KILLED=$KILLS  SURVIVED=$SURV"
