#!/usr/bin/env bash
# -----------------------------------------------------------------------------
# anvil-test.sh — boot anvil, run the Stream 3 fixed-rate + peg-debt end-to-end
# scenario, assert exit-0, kill anvil.
#
# Self-contained: requires only `anvil` + `forge` on PATH (Foundry toolchain).
#
# Usage:   bash script/anvil-test.sh
# Returns: 0 on success, non-zero on any failure or assertion revert.
# -----------------------------------------------------------------------------
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_ROOT"

PORT=${PORT:-8545}
RPC_URL="http://127.0.0.1:${PORT}"
ANVIL_PID=""

cleanup() {
  if [[ -n "${ANVIL_PID}" ]]; then
    kill "${ANVIL_PID}" 2>/dev/null || true
    wait "${ANVIL_PID}" 2>/dev/null || true
  fi
}
trap cleanup EXIT

echo "==> launching anvil on :${PORT}"
# `--code-size-limit` lifts the EIP-170 24KB cap so the CDP contract can
# deploy. The full CDP (Cdp.sol + audit + Phase O ports) measures ~36KB;
# this is a known dev-time overhead and is the standard handling pattern
# for forge scripts that touch the full graph.
anvil --silent --port "${PORT}" --host 127.0.0.1 --code-size-limit 49152 &
ANVIL_PID=$!

# Wait for anvil to come up.
for i in 1 2 3 4 5 6 7 8 9 10; do
  if cast block-number --rpc-url "${RPC_URL}" >/dev/null 2>&1; then
    break
  fi
  sleep 0.5
done
cast block-number --rpc-url "${RPC_URL}" >/dev/null

echo "==> anvil ready (pid=${ANVIL_PID})"

# Run the script. Default Anvil account #0 PK.
DEPLOYER_PK="0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80"
echo "==> forge script test/anvil/CdpFixedRatePegDebt.s.sol"
DEPLOYER_PK="$DEPLOYER_PK" \
  forge script test/anvil/CdpFixedRatePegDebt.s.sol:CdpFixedRatePegDebtScript \
    --rpc-url "${RPC_URL}" \
    --broadcast \
    --skip-simulation \
    --slow \
    --disable-code-size-limit \
    -vv

echo "==> all scenarios passed"
