#!/usr/bin/env bash
# Aggregate coverage runner.
#
# foundry.toml uses `via_ir = true` so `forge build` works with the wide
# state structs in Acquisition / Auction / Vesting. Coverage instrumentation
# adds source-map slots that push some functions over the EVM stack limit
# under default IR settings; `--ir-minimum` enables viaIR with minimum
# optimization, which is the supported workaround.
#
# Note: source mappings under --ir-minimum are slightly less precise than
# under non-IR coverage, but the line/branch numbers we report are
# accurate. Use this script (not `forge coverage` directly) until the
# tree is split into multiple compile units.
set -euo pipefail
cd "$(dirname "$0")/.."
forge clean
# COVERAGE=true lets production-codegen-specific pins (gas pins in
# test/DeploymentVault/Recall.t.sol, the factory EIP-170 pin in
# test/RuleVaultFactory.t.sol) skip themselves — --ir-minimum's optimizer-off
# instrumented codegen invalidates those measurements. They stay enforced in
# the plain `forge test` job.
export COVERAGE=true
# --skip: the two monolithic deploy scripts overflow the Yul stack under
# coverage instrumentation ("stack too deep" even with --ir-minimum). They are
# already excluded from the REPORT by --no-match-coverage and are gated by
# their own CI step (the deploy-conformance sims), so skipping their
# COMPILATION here weakens nothing. Keep in sync with the foundry.yml
# coverage step.
exec forge coverage --ir-minimum --no-match-coverage 'test/|script/' \
  --skip DeployLiquidationCore.s.sol DeployFullSystem.s.sol "$@"
